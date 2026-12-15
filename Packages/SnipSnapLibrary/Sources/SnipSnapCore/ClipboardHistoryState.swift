import Foundation

public struct ClipboardHistoryState: Codable, Equatable, Sendable {
    public static let limit = 100
    public static let representationByteLimit = 16 * 1_024 * 1_024
    public static let entryByteLimit = 32 * 1_024 * 1_024
    public static let historyByteLimit = 96 * 1_024 * 1_024
    public private(set) var entries: [ClipboardEntry]
    public private(set) var tombstones: [UUID: Date]

    public private(set) var retentionTombstones: [UUID: Date]

    /// A trimmed unpin still supersedes the observed pin. A different device can pin it again.
    public private(set) var unpinnedThrough: [UUID: Date]

    private enum CodingKeys: String, CodingKey { case entries, tombstones, retentionTombstones, unpinnedThrough }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(entries: try values.decode([ClipboardEntry].self, forKey: .entries),
                  tombstones: try values.decodeIfPresent([UUID: Date].self, forKey: .tombstones) ?? [:],
                  retentionTombstones: try values.decodeIfPresent([UUID: Date].self, forKey: .retentionTombstones) ?? [:],
                  unpinnedThrough: try values.decodeIfPresent([UUID: Date].self, forKey: .unpinnedThrough) ?? [:])
    }

    public init(entries: [ClipboardEntry] = [], tombstones: [UUID: Date] = [:],
                retentionTombstones: [UUID: Date] = [:], unpinnedThrough: [UUID: Date] = [:]) {
        self.entries = entries
        self.tombstones = tombstones
        self.retentionTombstones = retentionTombstones
        self.unpinnedThrough = unpinnedThrough
        normalize()
    }

    public mutating func insert(_ entry: ClipboardEntry) {
        if let index = entries.firstIndex(where: { $0.hasSamePayload(as: entry) }) {
            entries[index].capturedAt = max(entries[index].capturedAt, entry.capturedAt)
            entries[index].modifiedAt = max(entries[index].modifiedAt, entry.modifiedAt)
        } else { entries.append(entry) }
        normalize()
    }

    public mutating func replace(_ entry: ClipboardEntry) {
        var entry = entry
        if let previous = entries.first(where: { $0.id == entry.id }), previous.isPinned != entry.isPinned {
            // The local clock can trail the device that made the last pin change.
            let last = max(previous.modifiedAt, previous.pinnedAt ?? .distantPast,
                           unpinnedThrough[previous.id] ?? .distantPast)
            if entry.modifiedAt <= last {
                entry.modifiedAt = Date(timeIntervalSinceReferenceDate: last.timeIntervalSinceReferenceDate.nextUp)
            }
            if let pin = previous.pinnedAt {
                for id in [previous.id] + previous.duplicateIDs {
                    unpinnedThrough[id] = max(unpinnedThrough[id] ?? .distantPast, pin)
                }
            } else {
                entry.pinnedAt = entry.modifiedAt
            }
        }
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
        normalize()
    }

    public mutating func setPinned(_ pinned: Bool, id: UUID, at date: Date = Date()) {
        guard var entry = entries.first(where: { $0.id == id }), entry.isPinned != pinned else { return }
        entry.pinnedAt = pinned ? date : nil
        entry.modifiedAt = date
        replace(entry)
    }

    public mutating func delete(id: UUID, at date: Date = Date()) {
        let entry = entries.first { $0.id == id || $0.duplicateIDs.contains(id) }
        for deletedID in [id] + (entry.map { [$0.id] + $0.duplicateIDs } ?? []) {
            tombstones[deletedID] = max(tombstones[deletedID] ?? .distantPast, date)
        }
        entries.removeAll { $0.id == (entry?.id ?? id) }
        normalize()
    }

    public mutating func clearUnpinned(at date: Date = Date()) {
        for entry in entries where !entry.isPinned {
            for id in [entry.id] + entry.duplicateIDs { retentionTombstones[id] = max(retentionTombstones[id] ?? .distantPast, date) }
        }
        entries.removeAll { !$0.isPinned }
    }

    public mutating func merge(_ other: ClipboardHistoryState) {
        for (id, date) in other.tombstones { tombstones[id] = max(tombstones[id] ?? .distantPast, date) }
        for (id, date) in other.retentionTombstones { retentionTombstones[id] = max(retentionTombstones[id] ?? .distantPast, date) }
        unpinnedThrough.merge(other.unpinnedThrough, uniquingKeysWith: max)
        entries.append(contentsOf: other.entries)
        normalize()
    }

    public static func ordered(_ entries: [ClipboardEntry]) -> [ClipboardEntry] {
        entries.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            let leftDate = lhs.pinnedAt ?? lhs.capturedAt
            let rightDate = rhs.pinnedAt ?? rhs.capturedAt
            if leftDate != rightDate { return leftDate > rightDate }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    public static func trimmed(_ entries: [ClipboardEntry], maximumEntryBytes: Int = entryByteLimit,
                               maximumHistoryBytes: Int = historyByteLimit, maximumCount: Int = limit) -> [ClipboardEntry] {
        var bytes = 0; var examinedCount = 0; var budgetExhausted = false
        return entries.filter { entry in
            if entry.isPinned { return true }
            guard !budgetExhausted, examinedCount < maximumCount else { return false }
            examinedCount += 1
            guard entry.retentionByteCount <= maximumEntryBytes else { return false }
            guard entry.retentionByteCount <= maximumHistoryBytes - bytes else {
                budgetExhausted = true
                return false
            }
            bytes += entry.retentionByteCount
            return true
        }
    }

    private mutating func normalize() {
        propagateExplicitDeletionsAcrossAliases()
        for index in entries.indices {
            guard let pin = entries[index].pinnedAt,
                  let withdrawn = unpinnedThrough[entries[index].pinOriginID], withdrawn >= pin else { continue }
            entries[index].pinnedAt = nil
        }
        let liveEntries = entries.filter(isLive)
        let distinctIdentities = Self.mergingDuplicateIdentities(in: liveEntries)
        let distinctPayloads = Self.mergingDuplicatePayloads(in: distinctIdentities)
        applyRetentionBudgets(to: distinctPayloads)
    }

    private mutating func propagateExplicitDeletionsAcrossAliases() {
        for entry in entries {
            let ids = [entry.id] + entry.duplicateIDs
            if let deletedAt = ids.compactMap({ tombstones[$0] }).max() {
                for id in ids { tombstones[id] = max(tombstones[id] ?? .distantPast, deletedAt) }
            }
        }
    }

    private func isLive(_ entry: ClipboardEntry) -> Bool {
        let ids = [entry.id] + entry.duplicateIDs
        return ids.allSatisfy { tombstones[$0] == nil }
            && (entry.isPinned || ids.allSatisfy { entry.modifiedAt > (retentionTombstones[$0] ?? .distantPast) })
    }

    private static func mergingDuplicateIdentities(in entries: [ClipboardEntry]) -> [ClipboardEntry] {
        var byID: [UUID: ClipboardEntry] = [:]
        for entry in entries {
            if let old = byID[entry.id] {
                var latest = preferred(old, entry)
                latest.hasBeenShared = old.hasBeenShared || entry.hasBeenShared
                latest.duplicateIDs = Array(Set(old.duplicateIDs + entry.duplicateIDs)).sorted { $0.uuidString < $1.uuidString }
                byID[entry.id] = latest
            }
            else { byID[entry.id] = entry }
        }
        return Array(byID.values)
    }

    private static func mergingDuplicatePayloads(in entries: [ClipboardEntry]) -> [ClipboardEntry] {
        var byPayload: [String: ClipboardEntry] = [:]
        for entry in entries.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let key = entry.fingerprint
            guard let old = byPayload[key] else { byPayload[key] = entry; continue }
            let latest = preferred(old, entry)
            var merged = ClipboardEntry(id: min(old.id.uuidString, entry.id.uuidString) == old.id.uuidString ? old.id : entry.id,
                capturedAt: max(old.capturedAt, entry.capturedAt), sourceApplication: latest.sourceApplication,
                items: latest.items, plainText: latest.plainText,
                modifiedAt: latest.modifiedAt, sourceDeviceName: latest.sourceDeviceName,
                ownedFiles: latest.ownedFiles,
                duplicateIDs: Array(Set(old.duplicateIDs + entry.duplicateIDs + [old.id, entry.id])).sorted { $0.uuidString < $1.uuidString },
                hasBeenShared: old.hasBeenShared || entry.hasBeenShared, payloadFingerprint: latest.payloadFingerprint)
            let alreadyMerged = old.duplicateIDs.contains(entry.id) || entry.duplicateIDs.contains(old.id)
            if !alreadyMerged && (old.isPinned || entry.isPinned) {
                let newerPin = (old.pinnedAt ?? .distantPast) > (entry.pinnedAt ?? .distantPast) ? old : entry
                merged.inheritPin(from: newerPin)
                if merged.ownedFiles.isEmpty { merged.ownedFiles = old.ownedFiles.isEmpty ? entry.ownedFiles : old.ownedFiles }
            } else {
                merged.inheritPin(from: latest)
            }
            byPayload[key] = merged
        }
        return Array(byPayload.values)
    }

    /// Shorter history limits use the same independent budgets and pin protection as normal trimming.
    public mutating func limitUnpinned(to count: Int, at date: Date = Date()) -> Bool {
        guard count > 0, count < Self.limit else { return false }
        let previousCount = entries.count
        applyRetentionBudgets(to: entries, maximumCount: count, trimmedAt: date)
        return entries.count != previousCount
    }

    private mutating func applyRetentionBudgets(
        to normalized: [ClipboardEntry],
        maximumCount: Int = limit,
        trimmedAt: Date? = nil
    ) {
        let syncEligibleEntries = Self.trimmed(Self.ordered(normalized.filter(\.isSyncEligible)), maximumCount: maximumCount)
        let localOnlyEntries = Self.trimmed(Self.ordered(normalized.filter { !$0.isSyncEligible }), maximumCount: maximumCount)
        entries = Self.ordered(syncEligibleEntries + localOnlyEntries)
        let retainedIDs = Set(entries.map(\.id))
        let trimDate = trimmedAt ?? normalized.map(\.capturedAt).max() ?? .distantPast
        for entry in normalized where !retainedIDs.contains(entry.id) {
            for id in [entry.id] + entry.duplicateIDs {
                retentionTombstones[id] = max(retentionTombstones[id] ?? .distantPast, trimDate, entry.modifiedAt)
            }
        }
    }

    private static func preferred(_ lhs: ClipboardEntry, _ rhs: ClipboardEntry) -> ClipboardEntry {
        if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt ? lhs : rhs }
        // Replaying a constituent with the same timestamp must not undo the merged pin.
        if lhs.duplicateIDs.count != rhs.duplicateIDs.count {
            return lhs.duplicateIDs.count > rhs.duplicateIDs.count ? lhs : rhs
        }
        if lhs == rhs { return lhs }
        return preferredByStableEncoding(lhs, rhs)
    }

    private static func preferredByStableEncoding(_ lhs: ClipboardEntry, _ rhs: ClipboardEntry) -> ClipboardEntry {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let left = (try? encoder.encode(lhs)) ?? Data()
        let right = (try? encoder.encode(rhs)) ?? Data()
        return left.lexicographicallyPrecedes(right) ? rhs : lhs
    }
}
