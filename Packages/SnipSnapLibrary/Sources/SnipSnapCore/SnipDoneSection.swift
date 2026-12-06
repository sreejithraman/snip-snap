import Foundation

/// How long a Done snip stays in the All view. A per-device presentation choice, like `SnipDoneLimit`.
public enum SnipDoneWindow: Int, CaseIterable, Sendable {
    case anyTime = 0
    case today = 1
    case pastWeek = 7
    case pastMonth = 30

    private static let defaultsKey = "snipDoneDisplayWindow"

    public static func load(from defaults: UserDefaults) -> Self {
        guard let value = defaults.object(forKey: defaultsKey) as? Int else { return .anyTime }
        return Self(rawValue: value) ?? .anyTime
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    public func includes(_ snip: Snip, now: Date, calendar: Calendar) -> Bool {
        guard self != .anyTime, let completedAt = snip.completedAt else { return true }
        let start = calendar.startOfDay(for: now)
        guard let cutoff = calendar.date(byAdding: .day, value: 1 - rawValue, to: start) else { return true }
        return completedAt >= cutoff
    }
}

/// The Done section under a list's Not Done snips.
public struct SnipDoneSection: Equatable, Sendable {
    /// Every matching Done snip in the list, shown or not.
    public let doneCount: Int
    /// Done snips the count and age limits hide while the section is expanded.
    public let hiddenCount: Int
    public let isCollapsed: Bool

    public init(doneCount: Int, hiddenCount: Int, isCollapsed: Bool) {
        self.doneCount = doneCount
        self.hiddenCount = hiddenCount
        self.isCollapsed = isCollapsed
    }
}

public struct SnipDoneLayout: Equatable, Sendable {
    public let snips: [Snip]
    /// Nil when the list shows no Done section: another status filter, a search, or no Done snips.
    public let section: SnipDoneSection?

    /// Applies the Done section to one list's matching snips, keeping their sorted order.
    /// Limits apply only to the All status without a search, and never to pinned snips.
    /// `isRevealed` shows every Done snip for now without changing the saved limits.
    public static func make(
        orderedSnips: [Snip],
        limit: SnipDoneLimit,
        window: SnipDoneWindow,
        isCollapsed: Bool,
        isRevealed: Bool,
        completionFilter: SnipCompletionFilter = .all,
        query: String = "",
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> SnipDoneLayout {
        guard completionFilter == .all, query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SnipDoneLayout(snips: orderedSnips, section: nil)
        }
        let doneCount = orderedSnips.count { $0.isDone && !$0.isPinned }
        guard doneCount > 0 else { return SnipDoneLayout(snips: orderedSnips, section: nil) }
        if isCollapsed {
            return SnipDoneLayout(
                snips: orderedSnips.filter { !$0.isDone || $0.isPinned },
                section: SnipDoneSection(doneCount: doneCount, hiddenCount: 0, isCollapsed: true)
            )
        }
        if isRevealed {
            return SnipDoneLayout(
                snips: orderedSnips,
                section: SnipDoneSection(doneCount: doneCount, hiddenCount: 0, isCollapsed: false)
            )
        }
        var shown = 0
        let snips = orderedSnips.filter { snip in
            guard snip.isDone, !snip.isPinned else { return true }
            guard window.includes(snip, now: now, calendar: calendar),
                  limit == .unlimited || shown < limit.rawValue else { return false }
            shown += 1
            return true
        }
        return SnipDoneLayout(
            snips: snips,
            section: SnipDoneSection(doneCount: doneCount, hiddenCount: doneCount - shown, isCollapsed: false)
        )
    }
}

/// Lists whose Done section is collapsed on this device.
public enum SnipDoneCollapsedLists {
    private static let defaultsKey = "snipDoneCollapsedListIDs"

    public static func load(from defaults: UserDefaults) -> Set<UUID> {
        Set((defaults.stringArray(forKey: defaultsKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    public static func save(_ ids: Set<UUID>, to defaults: UserDefaults) {
        defaults.set(ids.map(\.uuidString).sorted(), forKey: defaultsKey)
    }
}
