import Foundation

public enum ClipboardContentType: CaseIterable, Sendable {
    case all, text, links, images, files

    public func includes(_ entry: ClipboardEntry) -> Bool {
        switch self {
        case .all: true
        case .text: !entry.plainText.isEmpty
        case .links: Self.isLink(entry.plainText)
        case .images: !entry.standaloneImageRepresentations.isEmpty
        case .files: !entry.fileURLs.isEmpty
        }
    }

    private static func isLink(_ text: String) -> Bool {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: candidate, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https": return url.host?.isEmpty == false
        case "mailto", "tel": return !url.path.isEmpty
        default: return false
        }
    }
}

/// Presentation choices for clipboard history, separate from its retention and sync order.
public struct ClipboardViewOptions: Equatable, Sendable {
    public var onlyPinned: Bool
    public var newestFirst: Bool
    public var contentType: ClipboardContentType

    public init(onlyPinned: Bool = false, newestFirst: Bool = true, contentType: ClipboardContentType = .all) {
        self.onlyPinned = onlyPinned
        self.newestFirst = newestFirst
        self.contentType = contentType
    }

    public func apply(to entries: [ClipboardEntry]) -> [ClipboardEntry] {
        let ordered = ClipboardHistoryState.ordered(entries.filter {
            (!onlyPinned || $0.isPinned) && contentType.includes($0)
        })
        guard newestFirst else {
            return ordered.filter(\.isPinned) + ordered.filter { !$0.isPinned }.reversed()
        }
        return ordered
    }
}
