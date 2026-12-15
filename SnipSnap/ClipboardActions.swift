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
        case (kVK_Return, .command): self = .toggleSelection
        case (kVK_Return, [.command, .shift]): self = .pasteInOrder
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
            case ("m", [.command, .shift]): self = .merge
            default: return nil
            }
        }
    }
}

struct ClipboardSelection {
    private(set) var id: UUID?
    private(set) var isSelecting = false
    private(set) var orderedIDs: [UUID] = []
    private var anchor: UUID?
    private var beforeRange: [UUID]?

    /// New captures can move rows. Never substitute a different entry into a selection.
    mutating func reconcile(_ entries: [ClipboardEntry], searching: Bool, reset: Bool = false) {
        if reset || entries.isEmpty { endSelecting() }
        if isSelecting {
            let live = Set(entries.map(\.id))
            orderedIDs.removeAll { !live.contains($0) }
            beforeRange?.removeAll { !live.contains($0) }
            if let anchor, !live.contains(anchor) { self.anchor = nil }
        }
        if !reset, let id, entries.contains(where: { $0.id == id }) { return }
        let recent = searching ? nil : entries.first { !$0.isPinned }
        id = (recent ?? entries.first)?.id
        anchor = id
        beforeRange = nil
    }

    mutating func beginSelecting() {
        isSelecting = true
    }

    mutating func endSelecting() {
        isSelecting = false
        orderedIDs = []
        anchor = id
        beforeRange = nil
    }

    mutating func select(_ id: UUID, toggle: Bool = false) {
        self.id = id
        anchor = id
        beforeRange = nil
        guard toggle || isSelecting else { return }
        isSelecting = true
        if let index = orderedIDs.firstIndex(of: id) {
            orderedIDs.remove(at: index)
        } else {
            orderedIDs.append(id)
        }
    }

    mutating func extend(to id: UUID, in entries: [ClipboardEntry]) {
        guard let start = entries.firstIndex(where: { $0.id == (anchor ?? self.id) }),
              let end = entries.firstIndex(where: { $0.id == id }) else { return }
        isSelecting = true
        self.id = id
        anchor = entries[start].id
        if beforeRange == nil { beforeRange = orderedIDs }
        orderedIDs = beforeRange ?? []
        let retained = Set(orderedIDs)
        for index in stride(from: start, through: end, by: start <= end ? 1 : -1) {
            let item = entries[index].id
            if !retained.contains(item) { orderedIDs.append(item) }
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
