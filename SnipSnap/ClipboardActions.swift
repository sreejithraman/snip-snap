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

    static func plainText(canPaste: Bool) -> Self {
        canPaste ? .pastePlainText : .copyPlainText
    }

    static func primary(pasteOnReturn: Bool, canPaste: Bool) -> Self {
        pasteOnReturn && canPaste ? .paste : .copy
    }
}

extension ClipboardEntry {
    var supportsPlainText: Bool {
        !plainText.isEmpty && fileURLs.isEmpty && standaloneImageRepresentations.isEmpty
    }
}

/// Only Clipboard's filter handles these keys. Normal editing, including marked text,
/// stays with the field editor.
enum ClipboardKey: Equatable {
    case move(Int)
    case perform(ClipboardAction)
    case cancel
    case preview
    case togglePin
    case copyPin(Int)
    case delete

    init?(code: UInt16, modifiers: NSEvent.ModifierFlags, characters: String? = nil,
          pasteOnReturn: Bool, canPaste: Bool) {
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        if flags == [.command, .option],
           let number = CommandNumberLayout.number(fromCharacters: characters) ?? CommandNumberLayout.number(fromKeyCode: code) {
            self = .copyPin(number)
            return
        }
        switch (Int(code), flags) {
        case (kVK_UpArrow, []): self = .move(-1)
        case (kVK_DownArrow, []): self = .move(1)
        case (kVK_Escape, []): self = .cancel
        case (kVK_Delete, [.command, .option]): self = .delete
        case (kVK_Return, _), (kVK_ANSI_KeypadEnter, _):
            switch flags {
            case []:
                self = .perform(.primary(pasteOnReturn: pasteOnReturn, canPaste: canPaste))
            case .option:
                self = .perform(.primary(pasteOnReturn: !pasteOnReturn, canPaste: canPaste))
            case [.option, .shift]:
                self = .perform(.plainText(canPaste: canPaste))
            default: return nil
            }
        default:
            switch (characters?.lowercased(), flags) {
            case ("y", .command): self = .preview
            case ("p", .command): self = .togglePin
            default: return nil
            }
        }
    }
}

struct ClipboardSelection {
    private(set) var id: UUID?

    /// Keep the selected identity across captures and pin changes. A new search
    /// starts at the first match, while opening history prefers recent copies.
    mutating func reconcile(_ entries: [ClipboardEntry], searching: Bool, reset: Bool = false) {
        if !reset, let id, entries.contains(where: { $0.id == id }) { return }
        let recent = searching ? nil : entries.first { !$0.isPinned }
        id = (recent ?? entries.first)?.id
    }

    mutating func select(_ id: UUID) { self.id = id }

    mutating func move(_ delta: Int, in entries: [ClipboardEntry]) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        id = entries[min(max(0, index + delta), entries.count - 1)].id
    }

    static func filter(
        _ entries: [ClipboardEntry], by query: String,
        additionalText: (ClipboardEntry) -> String = { _ in "" }
    ) -> [ClipboardEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return entries }
        return entries.filter {
            $0.searchText.localizedStandardContains(needle) || additionalText($0).localizedStandardContains(needle)
        }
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
