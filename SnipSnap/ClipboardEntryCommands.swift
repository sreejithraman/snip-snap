import AppKit
import SnipSnapCore
import SwiftUI

/// Everything a Clipboard row offers. The context menu lists them all; the hover
/// buttons and accessibility actions reuse the same titles and shortcuts.
enum ClipboardEntryCommand: Hashable {
    case copy
    case paste(title: String)
    case plainText(pastes: Bool)
    case preview
    case editText
    case namePin
    case pinShortcut
    case togglePin(isPinned: Bool)
    /// The submenu of lists; choosing one runs `addTo`.
    case addToList
    case addTo(listID: UUID)
    case select(isChosen: Bool)
    case merge
    case inOrder(pastes: Bool)
    case delete

    var title: String {
        switch self {
        case .copy: String(localized: "Copy")
        case .paste(let title): title
        case .plainText(let pastes): pastes ? String(localized: "Paste as Plain Text") : String(localized: "Copy as Plain Text")
        case .preview: String(localized: "Preview")
        case .editText: String(localized: "Edit Text…")
        case .namePin: String(localized: "Name Pin…")
        case .pinShortcut: String(localized: "Copy Pin Shortcut")
        case .togglePin(let isPinned): isPinned ? String(localized: "Unpin") : String(localized: "Pin")
        case .addToList, .addTo: String(localized: "Add to List")
        case .select(let isChosen): isChosen ? String(localized: "Deselect") : String(localized: "Select")
        case .merge: String(localized: "Merge…")
        case .inOrder(let pastes): pastes ? String(localized: "Paste in Order") : String(localized: "Copy in Order")
        case .delete: String(localized: "Delete")
        }
    }

    var systemImage: String {
        switch self {
        case .copy: "doc.on.doc"
        case .paste: "doc.on.clipboard"
        case .plainText: "textformat"
        case .preview: "eye"
        case .editText: "pencil"
        case .namePin: "tag"
        case .pinShortcut: "command"
        case .togglePin(let isPinned): isPinned ? "pin.slash" : "pin"
        case .addToList, .addTo: "plus"
        case .select: "checkmark.circle"
        case .merge: "arrow.triangle.merge"
        case .inOrder: "list.number"
        case .delete: "trash"
        }
    }
}

/// The keys `ClipboardKey` handles, shown beside the command they run.
struct ClipboardEntryShortcut: Hashable {
    let key: KeyEquivalent
    let modifiers: EventModifiers
    let symbol: String

    static let returnKey = Self(key: .return, modifiers: [], symbol: "↩")
    static let optionReturn = Self(key: .return, modifiers: .option, symbol: "⌥↩")
    static let optionShiftReturn = Self(key: .return, modifiers: [.option, .shift], symbol: "⌥⇧↩")
    static let commandReturn = Self(key: .return, modifiers: .command, symbol: "⌘↩")
    static let shiftCommandReturn = Self(key: .return, modifiers: [.command, .shift], symbol: "⇧⌘↩")
    static let preview = Self(key: "y", modifiers: .command, symbol: "⌘Y")
    static let togglePin = Self(key: "p", modifiers: .command, symbol: "⌘P")
    static let merge = Self(key: "m", modifiers: [.command, .shift], symbol: "⇧⌘M")
    static let delete = Self(key: .delete, modifiers: [.command, .option], symbol: "⌥⌘⌫")

    var keyboardShortcut: KeyboardShortcut { KeyboardShortcut(key, modifiers: modifiers) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.symbol == rhs.symbol }
    func hash(into hasher: inout Hasher) { hasher.combine(symbol) }
}

/// What a row can do where it renders. Search rows have no keyboard selection,
/// so they show no shortcuts and can't enter multi-select.
struct ClipboardEntryCommandContext {
    var pasteTitle: String?
    var pasteOnReturn = false
    var handlesKeys = false
    var presentsEditors = false
    var canSelect = false
    var isSelecting = false
    var isChosen = false
    var chosenCount = 0
    var chosenAreText = false
    /// Lists an entry can be added to, in the panel's order.
    var lists: [SnipList] = []

    static func pasteTitle(for app: NSRunningApplication?) -> String? {
        guard let app else { return nil }
        return app.localizedName.map { String(localized: "Paste in \($0)") } ?? String(localized: "Paste")
    }

    private var primary: ClipboardAction {
        .primary(pasteOnReturn: pasteOnReturn, canPaste: pasteTitle != nil)
    }

    /// The trailing buttons a hovered or keyboard-selected row shows.
    func rowActions(for entry: ClipboardEntry) -> [ClipboardEntryCommand] {
        (pasteTitle.map { [.paste(title: $0)] } ?? []) + [.preview, .togglePin(isPinned: entry.isPinned)]
    }

    func menu(for entry: ClipboardEntry) -> [[ClipboardEntryCommand]] {
        let pastes = pasteTitle != nil
        var delivery: [ClipboardEntryCommand] = [.copy]
        if let pasteTitle { delivery.append(.paste(title: pasteTitle)) }
        if entry.showsPlainTextAction { delivery.append(.plainText(pastes: pastes)) }
        var content: [ClipboardEntryCommand] = [.preview]
        if presentsEditors, entry.canEditClipboardText { content.append(.editText) }
        var pinning: [ClipboardEntryCommand] = []
        if entry.isPinned {
            if presentsEditors { pinning.append(.namePin) }
            pinning.append(.pinShortcut)
        }
        pinning.append(.togglePin(isPinned: entry.isPinned))
        if !lists.isEmpty { pinning.append(.addToList) }
        var selecting: [ClipboardEntryCommand] = []
        if canSelect {
            selecting.append(.select(isChosen: isSelecting && isChosen))
            if isSelecting, chosenCount > 1 {
                if chosenAreText { selecting.append(.merge) }
                selecting.append(.inOrder(pastes: pastes))
            }
        }
        return [delivery, content, pinning, selecting, [.delete]].filter { !$0.isEmpty }
    }

    func shortcut(for command: ClipboardEntryCommand) -> ClipboardEntryShortcut? {
        guard handlesKeys else { return nil }
        switch command {
        case .copy: return primary == .copy ? .returnKey : .optionReturn
        case .paste: return primary == .paste ? .returnKey : .optionReturn
        case .plainText: return .optionShiftReturn
        case .preview: return .preview
        case .togglePin: return .togglePin
        case .select: return .commandReturn
        case .merge: return .merge
        case .inOrder: return .shiftCommandReturn
        case .delete: return .delete
        case .editText, .namePin, .pinShortcut, .addToList, .addTo: return nil
        }
    }

    func help(for command: ClipboardEntryCommand) -> String {
        shortcut(for: command).map { "\(command.title) (\($0.symbol))" } ?? command.title
    }
}

/// Reads the paste destination for the rows inside it, so an app switch elsewhere
/// re-renders only those rows, not the panel and its focused fields.
struct ClipboardPasteTargetReader<Content: View>: View {
    @ObservedObject var destination: ClipboardDestination
    let canPaste: Bool
    @ViewBuilder let content: (NSRunningApplication?) -> Content

    var body: some View {
        let app = destination.application
        content(canPaste && app?.isTerminated == false ? app : nil)
    }
}
