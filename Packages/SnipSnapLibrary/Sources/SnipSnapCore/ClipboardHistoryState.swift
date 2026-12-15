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
                  unpinnedThrough: try values.decodeIfPresent([UUID: Date].self, forKey: .unpinnedThrough))
    }

    public init(entries: [ClipboardEntry] = [], tombstones: [UUID: Date] = [:],
                retentionTombstones: [UUID: Date] = [:], unpinnedThrough: [UUID: Date]? = [:]) {
        self.entries = entries
        self.tombstones = tombstones
        self.retentionTombstones = retentionTombstones
        self.unpinnedThrough = unpinnedThrough ?? Self.legacyWithdrawals(in: entries)
        normalize()
    }

    // Only older stores and manifests omit the map. Before text editing, an unpin was
    // the sole operation advancing an unpinned entry's modifiedAt beyond its capture.
    private static func legacyWithdrawals(in entries: [ClipboardEntry]) -> [UUID: Date] {
        var withdrawals: [UUID: Date] = [:]
        for entry in entries where !entry.isPinned && entry.textEditedAt == nil && entry.modifiedAt > entry.capturedAt {
            for id in [entry.id] + entry.duplicateIDs {
                withdrawals[id] = max(withdrawals[id] ?? .distantPast, entry.modifiedAt)
            }
        }
        return withdrawals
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
        let distinctIdentities = mergingDuplicateIdentities(in: entries.filter(isLive))
        let distinctPayloads = Self.mergingDuplicatePayloads(in: distinctIdentities)
        applyRetentionBudgets(to: distinctPayloads)
    }

    private mutating func propagateExplicitDeletionsAcrossAliases() {
        guard !tombstones.isEmpty else { return }
        // Offline edits can connect overlapping sets of aliases. Finish propagating
        // the latest deletion before filtering out the entries that connect them.
        let groups = entries.filter { !$0.duplicateIDs.isEmpty }.map { [$0.id] + $0.duplicateIDs }
        var changed: Bool
        repeat {
            changed = false
            for ids in groups {
                guard let deletedAt = ids.compactMap({ tombstones[$0] }).max() else { continue }
                for id in ids where tombstones[id] != deletedAt {
                    tombstones[id] = deletedAt
                    changed = true
                }
            }
        } while changed
    }

    private func isLive(_ entry: ClipboardEntry) -> Bool {
        let ids = [entry.id] + entry.duplicateIDs
        return ids.allSatisfy { tombstones[$0] == nil }
            && (entry.isPinned || ids.allSatisfy { entry.modifiedAt > (retentionTombstones[$0] ?? .distantPast) })
    }

    private func mergingDuplicateIdentities(in entries: [ClipboardEntry]) -> [ClipboardEntry] {
        // An edited entry and an older copy from another device can still represent
        // the same pin even though their text (and therefore fingerprints) differs.
        var owners: [UUID: UUID] = [:]
        var groups: [UUID: ClipboardEntry] = [:]
        for entry in entries.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            var current = entry
            for id in [entry.id] + entry.duplicateIDs {
                guard let owner = owners[id], let prior = groups.removeValue(forKey: owner) else { continue }
                current = Self.combined(prior, current)
            }
            groups[current.id] = current
            for id in [current.id] + current.duplicateIDs { owners[id] = current.id }
        }
        if groups.values.contains(where: { $0.textEditedAt != nil }) {
            for original in entries {
                guard let owner = owners[original.id], let winner = groups[owner],
                      let copy = original.recapture(after: winner),
                      owners[copy.id] == nil, isLive(copy) else { continue }
                groups[copy.id] = groups[copy.id].map { Self.combined($0, copy) } ?? copy
            }
        }
        return Array(groups.values)
    }

    private static func mergingDuplicatePayloads(in entries: [ClipboardEntry]) -> [ClipboardEntry] {
        var byPayload: [String: ClipboardEntry] = [:]
        for entry in entries.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let key = entry.fingerprint
            guard let old = byPayload[key] else { byPayload[key] = entry; continue }
            byPayload[key] = combined(old, entry)
        }
        return Array(byPayload.values)
    }

    private static func combined(_ old: ClipboardEntry, _ entry: ClipboardEntry) -> ClipboardEntry {
        if old == entry { return old }
        var merged = preferred(old, entry)
        var aliases = Set(old.duplicateIDs + entry.duplicateIDs)
        if old.id != entry.id {
            aliases.formUnion([old.id, entry.id])
            let canonical = min(old.id.uuidString, entry.id.uuidString) == old.id.uuidString ? old.id : entry.id
            merged.adoptIdentity(canonical)
        }
        merged.duplicateIDs = aliases.sorted { $0.uuidString < $1.uuidString }
        if old.hasSamePayload(as: entry) { merged.capturedAt = max(old.capturedAt, entry.capturedAt) }
        merged.modifiedAt = max(old.modifiedAt, entry.modifiedAt)
        merged.hasBeenShared = old.hasBeenShared || entry.hasBeenShared

        // normalize() already removed withdrawn pins. An offline recapture can advance
        // recency, but only an explicit unpin should remove a surviving pin.
        if let pin = [old, entry].filter(\.isPinned).max(by: { lhs, rhs in
            if lhs.pinnedAt == rhs.pinnedAt { return lhs.pinOriginID.uuidString > rhs.pinOriginID.uuidString }
            return (lhs.pinnedAt ?? .distantPast) < (rhs.pinnedAt ?? .distantPast)
        }) {
            merged.inheritPin(from: pin)
            if merged.ownedFiles.isEmpty { merged.ownedFiles = pin.ownedFiles }
        }
        return merged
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
        if lhs.textEditedAt != rhs.textEditedAt {
            return (lhs.textEditedAt ?? .distantPast) > (rhs.textEditedAt ?? .distantPast) ? lhs : rhs
        }
        if lhs.textEditedAt != nil, lhs.fingerprint != rhs.fingerprint {
            return lhs.fingerprint > rhs.fingerprint ? lhs : rhs
        }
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
