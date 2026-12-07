import SnipSnapCore
import Foundation

enum SnipCompletionLanguage {
    static let done = String(localized: .snipCompletionDone)
    static let notDone = String(localized: .snipCompletionNotDone)
    static let toggle = String(localized: .snipCompletionToggle)

    static func actionTitle(isDone: Bool) -> String {
        stateTitle(isDone: !isDone)
    }

    static func menuActionTitle(isDone: Bool) -> String {
        isDone ? String(localized: "Mark Not Done") : String(localized: "Mark Done")
    }

    static func stateTitle(isDone: Bool) -> String {
        isDone ? done : notDone
    }

}

extension SnipSortMode {
    var title: String {
        switch self {
        case .chronological: String(localized: "Newest first")
        case .oldestFirst: String(localized: "Oldest first")
        case .manual: String(localized: "Manual")
        }
    }
}

extension SnipDoneLimit {
    var title: String {
        self == .unlimited ? String(localized: "Unlimited") : rawValue.formatted()
    }
}

extension SnipDoneWindow {
    var title: String {
        switch self {
        case .anyTime: String(localized: "Any time")
        case .today: String(localized: "Today")
        case .pastWeek: String(localized: "Past 7 days")
        case .pastMonth: String(localized: "Past 30 days")
        }
    }
}

extension SnipDoneSection {
    var headerTitle: String {
        String(localized: "Done · \(doneCount)")
    }

    var hiddenTitle: String {
        String(localized: "\(hiddenCount) Done hidden")
    }

    static let showHiddenTitle = String(localized: "Show")
    static func toggleTitle(isCollapsed: Bool) -> String {
        isCollapsed ? String(localized: "Expand Done") : String(localized: "Collapse Done")
    }
}

extension SnipCompletionFilter {
    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .done: SnipCompletionLanguage.done
        case .notDone: SnipCompletionLanguage.notDone
        }
    }

    var emptyStateTitle: String {
        switch self {
        case .all: String(localized: "Nothing captured yet")
        case .done: String(localized: "No done snips")
        case .notDone: String(localized: "No unfinished snips")
        }
    }
}

extension SnipOriginFilter {
    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .agent: String(localized: "Agent only")
        case .human: String(localized: "Human only")
        }
    }

    var emptyStateTitle: String {
        switch self {
        case .all: String(localized: "Nothing captured yet")
        case .agent: String(localized: "No agent snips")
        case .human: String(localized: "No human snips")
        }
    }
}

extension SnipList {
    var displayName: String {
        guard id == Self.inboxID, name == "Inbox" else { return name }
        return String(localized: "Inbox")
    }
}

extension Snip {
    var displaySourceLabel: String {
        if origin == .agent {
            return [String(localized: "Agent"), agentContextLabel]
                .compactMap { $0 }
                .joined(separator: " — ")
        }
        if let source {
            let label = source.conciseLabel
            if !label.isEmpty { return label }
        }
        return switch origin {
        case .selection: String(localized: "Captured Selection")
        case .quickEntry: String(localized: "Snip Snap — Quick Entry")
        case .clipboard: String(localized: "Clipboard")
        case .share: String(localized: "Shared")
        case .agent: String(localized: "Agent")
        }
    }

    var agentContextLabel: String? {
        guard origin == .agent else { return nil }
        return source?.agentContext?.displayLabel
    }
}

extension SnipImportPreview {
    var localizedSummary: String {
        var parts = [totalSnipCount == 1
            ? String(localized: "1 snip")
            : String(localized: "\(totalSnipCount) snips")]
        if addedSnipCount > 0 {
            parts.append(String(localized: "\(addedSnipCount) new"))
        }
        if recoveredSnipCount > 0 {
            parts.append(recoveredSnipCount == 1
                ? String(localized: "1 recovered snip")
                : String(localized: "\(recoveredSnipCount) recovered snips"))
        }
        if addedListCount > 0 {
            parts.append(addedListCount == 1
                ? String(localized: "1 new list")
                : String(localized: "\(addedListCount) new lists"))
        }
        if addedAttachmentCount > 0 {
            parts.append(addedAttachmentCount == 1
                ? String(localized: "1 attachment")
                : String(localized: "\(addedAttachmentCount) attachments"))
        }
        return parts.joined(separator: ", ")
    }
}
