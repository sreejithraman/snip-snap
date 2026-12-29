import CloudKit
import CryptoKit
import Foundation

public enum ClipboardCloudError: Error, Equatable, LocalizedError {
    case conflict, accountChanged, unavailable, invalidPayload, busy, payloadTooLarge
    /// History must be set aside before syncing again: the bound account has a new sync
    /// generation, or a set-aside hasn't finished.
    case syncGenerationChanged
    public var errorDescription: String? {
        switch self {
        case .conflict: String(localized: "Clipboard history changed on another device. Try syncing again.", bundle: .main)
        case .accountChanged, .syncGenerationChanged: String(localized: "Clipboard history belongs to a different iCloud account or library.", bundle: .main)
        case .unavailable: String(localized: "Clipboard sync is unavailable. Try again later.", bundle: .main)
        case .invalidPayload: String(localized: "A clipboard item could not be read.", bundle: .main)
        case .busy: String(localized: "Clipboard history is syncing.", bundle: .main)
        case .payloadTooLarge: String(localized: "This clipboard entry exceeds the 32 MB size limit.", bundle: .main)
        }
    }
}

package struct ClipboardCloudSnapshot: Sendable {
    package var entries: [UUID: Data]
    package var tombstones: [UUID: Date]
    package var retentionTombstones: [UUID: Date]
    package var unpinnedThrough: [UUID: Date]?
    package var version: Data?
    package init(entries: [UUID: Data] = [:], tombstones: [UUID: Date] = [:],
                 retentionTombstones: [UUID: Date] = [:], unpinnedThrough: [UUID: Date]? = [:], version: Data? = nil) {
        self.entries = entries
        self.tombstones = tombstones
        self.retentionTombstones = retentionTombstones
        self.unpinnedThrough = unpinnedThrough
        self.version = version
    }

    /// Whether both hold the same history, whichever manifest version it was read from.
    func hasSameHistory(as other: ClipboardCloudSnapshot) -> Bool {
        tombstones == other.tombstones && retentionTombstones == other.retentionTombstones
            && unpinnedThrough == other.unpinnedThrough && entries == other.entries
    }
}

package final class ClipboardCloudCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    package func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    package func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw CancellationError() }
    }
}

package protocol ClipboardCloudTransport: Sendable {
    func fetch() async throws -> ClipboardCloudSnapshot
    /// Like `fetch()`, but takes a payload from `localPayloads` instead of downloading it when the
    /// bytes match iCloud's digest. `localPayloads` gets entry IDs and returns this device's own
    /// encoding of each entry it has.
    func fetch(
        reusing localPayloads: @escaping @Sendable (Set<UUID>) async throws -> [UUID: Data]
    ) async throws -> ClipboardCloudSnapshot
    func save(_ snapshot: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws
}

extension ClipboardCloudTransport {
    package func fetch(
        reusing localPayloads: @escaping @Sendable (Set<UUID>) async throws -> [UUID: Data]
    ) async throws -> ClipboardCloudSnapshot {
        try await fetch()
    }
}

/// Immutable entry assets keep an edit from retransferring the rest of history.
/// One compare-and-swap manifest makes merging history and its tombstones atomic.
package enum ClipboardCloudRecordCodec {
    package static func manifestRecord(id: CKRecord.ID) -> CKRecord {
        CKRecord(recordType: "SnipSnapClipboardManifest", recordID: id)
    }
    package static func payloadRecord(id: CKRecord.ID) -> CKRecord {
        CKRecord(recordType: "SnipSnapClipboardPayload", recordID: id)
    }
    package static func setPayload(_ url: URL, on record: CKRecord) { record["payload"] = CKAsset(fileURL: url) }
}

package struct ClipboardCloudPayloadReference: Codable, Equatable {
    package let recordName: String
    package let digest: String
    package init(data: Data, recordName: String = UUID().uuidString) {
        self.recordName = recordName
        digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

package actor CloudKitClipboardTransport: ClipboardCloudTransport {
    private struct Manifest: Codable {
        var entries: [UUID: ClipboardCloudPayloadReference]
        var tombstones: [UUID: Date]
        var retentionTombstones: [UUID: Date]?
        var unpinnedThrough: [UUID: Date]?
    }
    private let calls: CloudKitDatabaseCalls
    private let zone: CKRecordZone.ID
    private let bound: CloudKitCallBound
    /// Payloads by record name: those the last manifest lists, and those a save gave a name but
    /// hasn't published yet.
    private var cache: [String: Data] = [:]
    private var uploaded: Set<String> = []
    private var zoneReady = false
    private var fetchedReferences: Set<String> = []
    /// Whether iCloud may have taken a manifest this device got no answer for.
    private var manifestOutcomeUnknown = false
    /// CloudKit refuses a request for more than 400 records.
    private static let recordsPerRequest = 400
    package init(database: CKDatabase, generation: String, bound: CloudKitCallBound = .standard) {
        self.init(generation: generation, bound: bound, calls: .live(database: database, bound: bound))
    }
    init(generation: String, bound: CloudKitCallBound, calls: CloudKitDatabaseCalls) {
        self.calls = calls
        self.bound = bound
        let digest = Self.digest(Data(generation.utf8))
        zone = CKRecordZone.ID(zoneName: "SnipSnapClipboard-" + String(digest.prefix(24)))
    }
    private func prepare() async throws {
        guard !zoneReady else { return }
        _ = try await calls.saveZone(CKRecordZone(zoneID: zone), .small)
        zoneReady = true
    }
    package func fetch() async throws -> ClipboardCloudSnapshot {
        try await fetch(reusing: { _ in [:] })
    }
    /// Reads without creating the zone; only `save` creates it.
    package func fetch(
        reusing localPayloads: @escaping @Sendable (Set<UUID>) async throws -> [UUID: Data]
    ) async throws -> ClipboardCloudSnapshot {
        let record: CKRecord
        do { record = try await transferRecord(CKRecord.ID(recordName: "manifest", zoneID: zone)) }
        catch let error as CKError where error.code == .unknownItem {
            adoptReferences([])
            return ClipboardCloudSnapshot()
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            // The zone is gone, so the next save creates it again.
            cache = [:]; uploaded = []; fetchedReferences = []; zoneReady = false; manifestOutcomeUnknown = false
            return ClipboardCloudSnapshot()
        }
        guard let asset = record["payload"] as? CKAsset, let url = asset.fileURL else { throw ClipboardCloudError.invalidPayload }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        adoptReferences(Set(manifest.entries.values.map(\.recordName)))
        // A launch starts with nothing cached, but most payloads match an entry on disk.
        if !manifest.entries.isEmpty, fetchedReferences.isDisjoint(with: cache.keys) {
            let local = try await localPayloads(Set(manifest.entries.keys))
            for (id, reference) in manifest.entries {
                guard let data = local[id], Self.digest(data) == reference.digest else { continue }
                cache[reference.recordName] = data
            }
        }
        var entries: [UUID: Data] = [:]
        for (id, reference) in manifest.entries {
            let recordName = reference.recordName
            if let data = cache[recordName] { entries[id] = data; continue }
            let payload = try await transferRecord(CKRecord.ID(recordName: recordName, zoneID: zone))
            guard let asset = payload["payload"] as? CKAsset, let url = asset.fileURL else { throw ClipboardCloudError.invalidPayload }
            guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 64 * 1_024 * 1_024 else { throw ClipboardCloudError.payloadTooLarge }
            let data = try Data(contentsOf: url)
            guard Self.digest(data) == reference.digest else { throw ClipboardCloudError.invalidPayload }
            entries[id] = data; cache[recordName] = data; uploaded.insert(recordName)
        }
        return ClipboardCloudSnapshot(entries: entries, tombstones: manifest.tombstones,
                                      retentionTombstones: manifest.retentionTombstones ?? [:],
                                      unpinnedThrough: manifest.unpinnedThrough,
                                      version: try CloudRecordShadow.archive(record).data)
    }
    package func save(_ snapshot: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        do {
            try await publish(snapshot, cancellation: cancellation)
        } catch let error as CKError where Self.isMissingZone(error) {
            // The zone went away after the fetch. Another fetch notices, and the next save makes it again.
            throw ClipboardCloudError.conflict
        }
    }

    private func publish(_ snapshot: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        try cancellation.check()
        try await prepare()
        try cancellation.check()
        let record: CKRecord
        if let version = snapshot.version { record = try CloudRecordShadow(data: version).record() }
        else { record = try await firstManifestRecord(for: snapshot, cancellation: cancellation) }
        // If iCloud took that manifest, another device may have deleted some of its payloads since.
        // Storing them again would leave them unused, and the save below conflicts anyway.
        if !manifestOutcomeUnknown { try await checkUnpublishedPayloads() }
        // An entry that changed since an earlier try no longer needs its old payload's bytes here.
        let payloads = Set(snapshot.entries.values)
        cache = cache.filter { fetchedReferences.contains($0.key) || payloads.contains($0.value) }
        // The manifest's own name wins if an unpublished record holds the same bytes.
        let recordNames = Dictionary(cache.map { ($0.value, $0.key) },
                                     uniquingKeysWith: { fetchedReferences.contains($0) ? $0 : $1 })
        var references: [UUID: ClipboardCloudPayloadReference] = [:]
        for (id, data) in snapshot.entries {
            try cancellation.check()
            let recordName = recordNames[data] ?? UUID().uuidString
            // Kept before the upload, so another try replaces the record even if the response is lost.
            cache[recordName] = data
            references[id] = ClipboardCloudPayloadReference(data: data, recordName: recordName)
            guard !uploaded.contains(recordName) else { continue }
            let record = ClipboardCloudRecordCodec.payloadRecord(id: CKRecord.ID(recordName: recordName, zoneID: zone))
            try await saveAsset(data, record: record, policy: .allKeys, cancellation: cancellation)
            uploaded.insert(recordName)
        }
        let data = try Self.encode(Manifest(
            entries: references, tombstones: snapshot.tombstones,
            retentionTombstones: snapshot.retentionTombstones, unpinnedThrough: snapshot.unpinnedThrough
        ))
        // Includes payloads an earlier try stored for entries that have changed since.
        let published = Set(references.values.map(\.recordName))
        // Clips just deleted go first; leftovers of failed uploads can wait. The manifest takes one place.
        let unpublished = uploaded.subtracting(fetchedReferences).subtracting(published)
        let obsolete = Array(fetchedReferences.subtracting(published)) + unpublished
        let deleted = obsolete.prefix(Self.recordsPerRequest - 1)
        do {
            try await saveAsset(data, record: record, policy: .ifServerRecordUnchanged,
                                deleting: deleted.map { CKRecord.ID(recordName: $0, zoneID: zone) }, cancellation: cancellation)
        } catch let error as CKError {
            if Self.isConflict(error, recordID: record.recordID) { throw ClipboardCloudError.conflict }
            manifestOutcomeUnknown = CloudKitRetryPolicy.isTransient(error)
            throw error
        }
        cache = cache.filter { published.contains($0.key) }
        // A later save deletes the rest.
        uploaded = published.union(obsolete.dropFirst(deleted.count))
        fetchedReferences = published
    }

    /// The record for the first manifest in the zone. Before any payload is checked or stored, it saves
    /// an empty manifest, so the real one replaces a version. If the zone is made again meanwhile, that
    /// version is gone and the save conflicts instead of listing payloads that went with the old zone.
    /// Released versions read an empty manifest as no history.
    private func firstManifestRecord(
        for snapshot: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation
    ) async throws -> CKRecord {
        let record = ClipboardCloudRecordCodec.manifestRecord(id: CKRecord.ID(recordName: "manifest", zoneID: zone))
        guard !snapshot.entries.isEmpty else { return record }
        let empty = try Self.encode(Manifest(entries: [:], tombstones: [:], retentionTombstones: [:], unpinnedThrough: [:]))
        do {
            let saved = try await saveAsset(empty, record: record, policy: .ifServerRecordUnchanged, cancellation: cancellation)
            // iCloud had no manifest, so it holds none this device got no answer for.
            manifestOutcomeUnknown = false
            return saved
        } catch let error as CKError where Self.isConflict(error, recordID: record.recordID) {
            throw ClipboardCloudError.conflict
        }
    }

    private static func encode(_ manifest: Manifest) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try encoder.encode(manifest)
    }

    /// Takes the names the current manifest lists. Payloads stored for a manifest that was never
    /// published stay, so the next save lists them instead of storing them again.
    private func adoptReferences(_ references: Set<String>) {
        uploaded.subtract(fetchedReferences)
        cache = cache.filter { references.contains($0.key) || !fetchedReferences.contains($0.key) }
        uploaded.formUnion(references)
        fetchedReferences = references
        manifestOutcomeUnknown = false
    }

    /// Finds which payloads of earlier tries iCloud holds, including those whose upload got no answer.
    /// This try stores the missing ones again, and deletes the others it doesn't list. A manifest that
    /// lists a missing payload breaks sync on every device. Each record is checked, since a zone made
    /// again during an upload keeps only the later ones. That includes records about to be deleted:
    /// deleting a missing one could fail the whole manifest save.
    private func checkUnpublishedPayloads() async throws {
        let unpublished = uploaded.union(cache.keys).subtracting(fetchedReferences)
            .map { CKRecord.ID(recordName: $0, zoneID: zone) }
        for start in stride(from: 0, to: unpublished.count, by: Self.recordsPerRequest) {
            let ids = Array(unpublished[start..<min(start + Self.recordsPerRequest, unpublished.count)])
            let results = try await bound.read(.small) { [calls] in try await calls.recordMetadata(ids, .small) }
            for id in ids {
                switch results[id] {
                case .success?: uploaded.insert(id.recordName)
                case .failure(let error)? where (error as? CKError)?.code != .unknownItem: throw error
                case .failure?, nil: uploaded.remove(id.recordName)
                }
            }
        }
    }

    static func isMissingZone(_ error: CKError) -> Bool {
        if error.code == .zoneNotFound || error.code == .userDeletedZone { return true }
        guard error.code == .partialFailure, let nested = error.partialErrorsByItemID?.values else { return false }
        return nested.contains { ($0 as? CKError).map(isMissingZone) == true }
    }

    /// Whether iCloud no longer has the version being replaced: the record changed, or it's gone.
    package static func isConflict(_ error: CKError, recordID: CKRecord.ID) -> Bool {
        if error.code == .serverRecordChanged || error.code == .unknownItem { return true }
        guard error.code == .partialFailure,
              let nested = error.partialErrorsByItemID?[recordID] as? CKError else { return false }
        return nested.code == .serverRecordChanged || nested.code == .unknownItem
    }

    /// Returns the record as iCloud stored it, with its new version.
    @discardableResult
    private func saveAsset(_ data: Data, record: CKRecord, policy: CKModifyRecordsOperation.RecordSavePolicy,
                           deleting: [CKRecord.ID] = [], cancellation: ClipboardCloudCancellation) async throws -> CKRecord {
        try cancellation.check()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        ClipboardCloudRecordCodec.setPayload(url, on: record)
        try cancellation.check()
        let results = try await calls.modifyRecords([record], deleting, policy, true, .transfer)
        guard let result = results.saveResults[record.recordID] else { throw ClipboardCloudError.invalidPayload }
        return try result.get()
    }
    /// The caller reads the record's asset after this returns, so a late read changes nothing.
    private func transferRecord(_ id: CKRecord.ID) async throws -> CKRecord {
        try await bound.read(.transfer) { [calls] in try await calls.record(id, .transfer) }
    }
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
