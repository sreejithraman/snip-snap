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

    var showsPlainTextAction: Bool {
        supportsPlainText && (items.count > 1 || !containsOnlyText || hasFormatting)
    }
}

/// Only Clipboard's filter handles these keys. Normal editing, including marked text,
/// stays with the field editor.
enum ClipboardKey: Equatable {
    case move(Int)
    case extend(Int)
    case toggleSelection
    case merge
    case pasteInOrder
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
        case (kVK_UpArrow, .shift): self = .extend(-1)
        case (kVK_DownArrow, .shift): self = .extend(1)
        case (kVK_Escape, []): self = .cancel
        case (kVK_Delete, [.command, .option]): self = .delete
        case (kVK_Return, _), (kVK_ANSI_KeypadEnter, _):
            switch flags {
            case .command: self = .toggleSelection
            case [.command, .shift]: self = .pasteInOrder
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
            case ("m", [.command, .shift]): self = .merge
            default: return nil
            }
        }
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

struct ClipboardSelection {
    private(set) var id: UUID?
    private(set) var isSelecting = false
    private(set) var choices: [ClipboardEntryReference] = []
    private var anchor: UUID?
    private var beforeRange: [ClipboardEntryReference]?

    func position(of entry: ClipboardEntry) -> Int? {
        choices.firstIndex(of: ClipboardEntryReference(entry)).map { $0 + 1 }
    }

    func containsEditedEntry(in history: [ClipboardEntry]) -> Bool {
        choices.contains { choice in
            guard let entry = history.first(where: { $0.id == choice.id }) else { return false }
            return choice.fingerprint != entry.fingerprint
        }
    }

    func selectedEntries(in entries: [ClipboardEntry]) -> [ClipboardEntry] {
        let visible = Dictionary(uniqueKeysWithValues: entries.map { (ClipboardEntryReference($0), $0) })
        let resolved = choices.compactMap { visible[$0] }
        return resolved.count == choices.count ? resolved : []
    }

    /// An in-flight refresh has no actionable rows, but it must not exit selection mode.
    mutating func reconcile(_ entries: [ClipboardEntry]?, searching: Bool, reset: Bool = false) {
        guard let entries else { return }
        if reset || entries.isEmpty { endSelecting() }
        if isSelecting {
            let live = Set(entries.map(ClipboardEntryReference.init))
            choices.removeAll { !live.contains($0) }
            beforeRange?.removeAll { !live.contains($0) }
            if let anchor, !entries.contains(where: { $0.id == anchor }) { self.anchor = nil }
        }
        if !reset, let id, entries.contains(where: { $0.id == id }) { return }
        let recent = searching ? nil : entries.first { !$0.isPinned }
        id = (recent ?? entries.first)?.id
        anchor = id
        beforeRange = nil
    }

    mutating func beginSelecting() {
        endSelecting()
        isSelecting = true
    }

    mutating func endSelecting() {
        isSelecting = false
        choices = []
        anchor = id
        beforeRange = nil
    }

    mutating func select(_ entry: ClipboardEntry, toggle: Bool = false) {
        id = entry.id
        anchor = entry.id
        beforeRange = nil
        guard toggle || isSelecting else { return }
        isSelecting = true
        let choice = ClipboardEntryReference(entry)
        if let index = choices.firstIndex(of: choice) {
            choices.remove(at: index)
        } else {
            choices.append(choice)
        }
    }

    mutating func extend(to id: UUID, in entries: [ClipboardEntry]) {
        guard let start = entries.firstIndex(where: { $0.id == (anchor ?? self.id) }),
              let end = entries.firstIndex(where: { $0.id == id }) else { return }
        isSelecting = true
        self.id = id
        anchor = entries[start].id
        if beforeRange == nil { beforeRange = choices }
        choices = beforeRange ?? []
        let retained = Set(choices)
        for index in stride(from: start, through: end, by: start <= end ? 1 : -1) {
            let item = ClipboardEntryReference(entries[index])
            if !retained.contains(item) { choices.append(item) }
        }
    }

    mutating func move(_ delta: Int, in entries: [ClipboardEntry], extending: Bool = false) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let target = entries[min(max(0, index + delta), entries.count - 1)].id
        if extending {
            extend(to: target, in: entries)
        } else {
            id = target
            anchor = target
            beforeRange = nil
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
