import AppKit
import Carbon.HIToolbox
import SnipSnapCore

enum ClipboardAction {
    case copy
    case paste
    case pastePlainText
    case copyPlainText

    var pastes: Bool { self == .paste || self == .pastePlainText }
    var usesPlainText: Bool { self == .pastePlainText || self == .copyPlainText }

    /// The main action, or with Option the other one. Paste copies instead when it can't paste.
    static func main(_ use: PanelUseAction, alternate: Bool = false) -> Self {
        (use == .paste) != alternate ? .paste : .copy
    }

    static func plainText(_ use: PanelUseAction) -> Self {
        use == .paste ? .pastePlainText : .copyPlainText
    }
}

extension ClipboardEntry {
    var supportsPlainText: Bool {
        !plainText.isEmpty && fileURLs.isEmpty && standaloneImageRepresentations.isEmpty
    }

    var showsPlainTextAction: Bool {
        supportsPlainText && (items.count > 1 || !containsOnlyText || hasFormatting)
    }

    /// Text entries joined by new lines, in order, within the size one entry can hold.
    static func joinedText(_ entries: [ClipboardEntry]) -> String? {
        guard entries.count > 1, entries.allSatisfy(\.containsOnlyText) else { return nil }
        let text = entries.map(\.plainText).joined(separator: "\n")
        return text.utf8.count <= ClipboardHistoryState.representationByteLimit ? text : nil
    }
}

/// Selection and delivery refer to the content the user saw, even if the same ID is edited.
struct ClipboardEntryReference: Hashable, Sendable {
    let id: UUID
    let fingerprint: String

    init(_ entry: ClipboardEntry) {
        id = entry.id
        fingerprint = entry.fingerprint
    }
}

@MainActor
final class ClipboardDestination: ObservableObject {
    @Published var application: NSRunningApplication?
}

/// Wait only for the application we just activated. A third app, a new copy,
/// or a later panel invocation invalidates the request. Never retry a posted key.
@MainActor
enum ClipboardPasteDelivery {
    enum Result: Equatable {
        case posted
        case superseded
        case clipboardChanged
        case unavailable
    }

    static func deliver(
        to target: pid_t,
        frontmost: () -> pid_t?,
        isCurrent: () -> Bool,
        clipboardUnchanged: () -> Bool,
        canPaste: () -> Bool,
        post: (pid_t) -> Bool,
        deadline: ContinuousClock.Instant,
        modifiersReleased: () -> Bool = { true }
    ) async -> Result {
        while !Task.isCancelled, isCurrent() {
            guard clipboardUnchanged() else { return .clipboardChanged }
            guard canPaste(), ContinuousClock.now < deadline else { return .unavailable }
            let active = frontmost()
            if active == target {
                if modifiersReleased() {
                    guard clipboardUnchanged() else { return .clipboardChanged }
                    guard ContinuousClock.now < deadline else { return .unavailable }
                    return post(target) ? .posted : .unavailable
                }
            } else if active != nil && active != ProcessInfo.processInfo.processIdentifier {
                return .unavailable
            }
            do {
                try await Task.sleep(for: .milliseconds(12))
            } catch { return .superseded }
        }
        return .superseded
    }

    static func modifiersReleased() -> Bool {
        CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskShift, .maskAlternate, .maskControl]).isEmpty
    }
}
