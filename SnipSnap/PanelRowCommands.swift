import AppKit
import Carbon.HIToolbox
import SnipSnapCore
import SwiftUI

/// What Return, Command-1 to 9 and a row's leading control do with a snip or Clipboard entry.
enum PanelUseAction: String, CaseIterable, Identifiable {
    case copy
    case paste

    var id: Self { self }
    var other: Self { self == .copy ? .paste : .copy }

    var settingTitle: String {
        switch self {
        case .copy: String(localized: "Copy")
        case .paste: String(localized: "Paste into the previous app")
        }
    }
}

/// The main action setting, and whether Option is held to run the other one.
/// Rows observe it in their leading control only, so a key press re-renders
/// those controls and not the panel.
@MainActor
final class PanelUseState: ObservableObject {
    static let defaultsKey = "panelUseAction"
    /// Clipboard's earlier "Return in Clipboard" choice. A stored value seeds the setting once and is left in place.
    static let legacyClipboardKey = "clipboardPasteOnReturn"
    /// What a fresh install starts with.
    static let defaultSetting = PanelUseAction.copy

    @Published var setting: PanelUseAction {
        didSet { defaults.set(setting.rawValue, forKey: Self.defaultsKey) }
    }
    @Published private(set) var isOptionHeld = false
    private let defaults: UserDefaults
    private nonisolated(unsafe) var monitor: Any?
    private nonisolated(unsafe) var resignObserver: NSObjectProtocol?

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.defaultsKey), let saved = PanelUseAction(rawValue: raw) {
            setting = saved
        } else {
            if let pastes = defaults.object(forKey: Self.legacyClipboardKey) as? Bool {
                setting = pastes ? .paste : .copy
            } else {
                setting = Self.defaultSetting
            }
            defaults.set(setting.rawValue, forKey: Self.defaultsKey)
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    /// The action a click or Return runs now.
    var current: ClipboardAction { .main(setting, alternate: isOptionHeld) }

    func startMonitoringModifiers() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.update(modifiers: event.modifierFlags)
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.update(modifiers: []) }
        }
    }

    func update(modifiers: NSEvent.ModifierFlags) {
        let held = modifiers.intersection([.command, .control, .option, .shift]) == .option
        if held != isOptionHeld { isOptionHeld = held }
    }
}

/// Everything a row's context menu offers, for snips and Clipboard entries alike.
enum PanelRowCommand: Hashable {
    case copy
    case paste(title: String)
    case plainText(pastes: Bool)
    case togglePin(isPinned: Bool)
    case edit
    case merge
    case setDone(Bool)
    case preview
    case inOrder(pastes: Bool)
    /// The submenu of lists a snip can move to.
    case moveToList(title: String)
    /// The submenu of lists an entry can be added to.
    case addToList
    case addTo(listID: UUID, name: String)
    case delete

    var title: String {
        switch self {
        case .copy: String(localized: "Copy")
        case .paste(let title): title
        case .plainText(let pastes): pastes ? String(localized: "Paste as Plain Text") : String(localized: "Copy as Plain Text")
        case .togglePin(let isPinned): isPinned ? String(localized: "Unpin") : String(localized: "Pin")
        case .edit: String(localized: "Edit")
        case .merge: String(localized: "Merge")
        case .setDone(let done): SnipCompletionLanguage.menuActionTitle(isDone: !done)
        case .preview: String(localized: "Preview")
        case .inOrder(let pastes): pastes ? String(localized: "Paste in Order") : String(localized: "Copy in Order")
        case .moveToList(let title): title
        case .addToList: String(localized: "Add to List")
        case .addTo(_, let name): String(localized: "Add to \(name)")
        case .delete: String(localized: "Delete")
        }
    }

    var systemImage: String {
        switch self {
        case .copy: "doc.on.doc"
        case .paste: "doc.on.clipboard"
        case .plainText: "textformat"
        case .togglePin(let isPinned): isPinned ? "pin.slash" : "pin"
        case .edit: "pencil"
        case .merge: "arrow.triangle.merge"
        case .setDone(let done): done ? "checkmark" : "arrow.uturn.backward"
        case .preview: "eye"
        case .inOrder: "list.number"
        case .moveToList: "folder"
        case .addToList, .addTo: "plus"
        case .delete: "trash"
        }
    }
}

/// A key a row command answers to, shown beside it in menus and tooltips.
struct PanelRowShortcut: Hashable {
    let keyEquivalent: String
    let modifiers: NSEvent.ModifierFlags
    let symbol: String

    static let returnKey = Self(keyEquivalent: "\r", modifiers: [], symbol: "↩")
    static let optionReturn = Self(keyEquivalent: "\r", modifiers: .option, symbol: "⌥↩")
    static let optionShiftReturn = Self(keyEquivalent: "\r", modifiers: [.option, .shift], symbol: "⌥⇧↩")
    static let shiftCommandReturn = Self(keyEquivalent: "\r", modifiers: [.command, .shift], symbol: "⇧⌘↩")
    static let copy = Self(keyEquivalent: "c", modifiers: .command, symbol: "⌘C")
    static let edit = Self(keyEquivalent: "e", modifiers: .command, symbol: "⌘E")
    static let preview = Self(keyEquivalent: "y", modifiers: .command, symbol: "⌘Y")
    static let togglePin = Self(keyEquivalent: "p", modifiers: .command, symbol: "⌘P")
    static let delete = Self(
        keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!), modifiers: .command, symbol: "⌘⌫"
    )

    init(keyEquivalent: String, modifiers: NSEvent.ModifierFlags, symbol: String) {
        self.keyEquivalent = keyEquivalent
        self.modifiers = modifiers
        self.symbol = symbol
    }

    init(_ chord: ShortcutKeyChord) {
        self.init(keyEquivalent: chord.menuKeyEquivalent, modifiers: chord.eventModifierFlags, symbol: chord.displayName)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.symbol == rhs.symbol }
    func hash(into hasher: inout Hasher) { hasher.combine(symbol) }
}

/// One context menu for snips and Clipboard entries, in one order. It acts on
/// every selected row when the clicked row is selected.
struct PanelRowMenu {
    enum Kind { case snips, clipboard }

    var kind: Kind
    var count = 1
    /// "Paste in <App>", when a previous app can receive a paste.
    var pasteTitle: String?
    var use: PanelUseAction = .copy
    /// Global Search rows have no keyboard selection, so they show no keys.
    var showsShortcuts = true
    /// False for several Clipboard entries that aren't all text.
    var canDeliver = true
    var offersPlainText = false
    var allPinned = false
    var canEdit = false
    var canMerge = false
    var canMarkDone = false
    var canMarkNotDone = false
    var canPreview = false
    var canDeliverInOrder = false
    /// Snips: the "Move to List" title. Clipboard: lists an entry can be added to.
    var moveTitle: String?
    var lists: [SnipList] = []
    var mergeChord: ShortcutKeyChord = AppShortcutAction.merge.defaultChord
    var doneChord: ShortcutKeyChord = AppShortcutAction.toggleDone.defaultChord

    private var pastes: Bool { pasteTitle != nil && use == .paste }

    var sections: [[PanelRowCommand]] {
        var delivery: [PanelRowCommand] = []
        if canDeliver {
            delivery.append(.copy)
            if let pasteTitle { delivery.append(.paste(title: pasteTitle)) }
            if offersPlainText { delivery.append(.plainText(pastes: pastes)) }
        }
        var content: [PanelRowCommand] = [.togglePin(isPinned: allPinned)]
        if canEdit, count == 1 { content.append(.edit) }
        if canMerge, count > 1 { content.append(.merge) }
        var state: [PanelRowCommand] = []
        if kind == .snips {
            if canMarkDone { state.append(.setDone(true)) }
            if canMarkNotDone { state.append(.setDone(false)) }
        } else if canPreview, count == 1 {
            state.append(.preview)
        }
        if canDeliverInOrder, count > 1 { state.append(.inOrder(pastes: pasteTitle != nil)) }
        var lists: [PanelRowCommand] = []
        switch kind {
        case .snips:
            if let moveTitle { lists.append(.moveToList(title: moveTitle)) }
        case .clipboard:
            if self.lists.count == 1, let only = self.lists.first {
                lists.append(.addTo(listID: only.id, name: only.displayName))
            } else if !self.lists.isEmpty {
                lists.append(.addToList)
            }
        }
        return [delivery, content, state, lists, [.delete]].filter { !$0.isEmpty }
    }

    func shortcut(for command: PanelRowCommand) -> PanelRowShortcut? {
        guard showsShortcuts else { return nil }
        switch command {
        case .copy: return .copy
        case .paste: return use == .paste ? .returnKey : .optionReturn
        case .plainText: return .optionShiftReturn
        case .togglePin: return .togglePin
        case .edit: return .edit
        case .merge: return PanelRowShortcut(mergeChord)
        case .setDone: return PanelRowShortcut(doneChord)
        case .preview: return .preview
        case .inOrder: return .shiftCommandReturn
        case .delete: return .delete
        case .moveToList, .addToList, .addTo: return nil
        }
    }

    func help(for command: PanelRowCommand) -> String {
        shortcut(for: command).map { "\(command.title) (\($0.symbol))" } ?? command.title
    }

    /// Builds the AppKit menu. `submenu` fills Move to List and Add to List.
    @MainActor
    func makeMenu(
        perform: @escaping (PanelRowCommand) -> Void,
        submenu: (PanelRowCommand, NSMenu) -> Void = { _, _ in }
    ) -> NSMenu {
        let menu = NSMenu()
        menu.font = AppTypography.nativeFont(size: NSFont.systemFontSize)
        for (index, section) in sections.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for command in section {
                switch command {
                case .moveToList, .addToList:
                    menu.addPanelSubmenu(command.title, systemImage: command.systemImage) { submenu(command, $0) }
                default:
                    menu.addPanelAction(
                        command.title, systemImage: command.systemImage, isDestructive: command == .delete,
                        shortcut: shortcut(for: command)
                    ) { perform(command) }
                }
            }
        }
        return menu
    }
}

/// Keys rows answer to while a list or Clipboard has keyboard focus. Plain
/// typing, Space in Clipboard's filter, and marked text stay with the field.
enum PanelRowKey: Equatable {
    case move(Int)
    case extend(Int)
    case use(ClipboardAction)
    case inOrder
    case copy
    case togglePin
    case edit
    case preview
    case delete
    case selectAll
    case merge
    case cancel

    init?(
        code: UInt16, modifiers: NSEvent.ModifierFlags, characters: String? = nil,
        use: PanelUseAction, mergeChord: ShortcutKeyChord = AppShortcutAction.merge.defaultChord
    ) {
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        if UInt32(code) == mergeChord.keyCode, flags == mergeChord.eventModifierFlags {
            self = .merge
            return
        }
        switch (Int(code), flags) {
        case (kVK_UpArrow, []): self = .move(-1)
        case (kVK_DownArrow, []): self = .move(1)
        case (kVK_UpArrow, .shift): self = .extend(-1)
        case (kVK_DownArrow, .shift): self = .extend(1)
        case (kVK_Escape, []): self = .cancel
        case (kVK_Delete, .command): self = .delete
        case (kVK_Return, _), (kVK_ANSI_KeypadEnter, _):
            switch flags {
            case []: self = .use(.main(use))
            case .option: self = .use(.main(use, alternate: true))
            case [.option, .shift]: self = .use(.plainText(use))
            case [.command, .shift]: self = .inOrder
            default: return nil
            }
        default:
            guard flags == .command else { return nil }
            switch characters?.lowercased() {
            case "c": self = .copy
            case "e": self = .edit
            case "y": self = .preview
            case "p": self = .togglePin
            case "a": self = .selectAll
            default: return nil
            }
        }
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

    static func pasteTitle(for app: NSRunningApplication?) -> String? {
        guard let app else { return nil }
        return app.localizedName.map { String(localized: "Paste in \($0)") } ?? String(localized: "Paste")
    }
}

/// What clicking a row's leading control does, flipped while Option is held.
struct PanelUseLabel: Equatable {
    let action: ClipboardAction
    let pasteTitle: String?
    var isAlternate = false

    /// Paste without a destination copies instead, so the control says Copy.
    var pastes: Bool { action.pastes && pasteTitle != nil }
    var systemImage: String { pastes ? "doc.on.clipboard" : "doc.on.doc" }
    var title: String { pastes ? (pasteTitle ?? String(localized: "Paste")) : String(localized: "Copy") }
    var help: String { "\(title) (\(isAlternate ? "⌥↩" : "↩"))" }
}

/// What a row needs to say what its leading control does.
struct PanelUseSource {
    let use: PanelUseState
    let destination: ClipboardDestination
    let canPaste: Bool
}

/// Observes the setting, Option and the paste destination for one control only.
struct PanelUseReader<Content: View>: View {
    @ObservedObject private var use: PanelUseState
    @ObservedObject private var destination: ClipboardDestination
    private let canPaste: Bool
    private let content: (PanelUseLabel) -> Content

    init(_ source: PanelUseSource, @ViewBuilder content: @escaping (PanelUseLabel) -> Content) {
        use = source.use
        destination = source.destination
        canPaste = source.canPaste
        self.content = content
    }

    var body: some View {
        let app = canPaste && destination.application?.isTerminated == false ? destination.application : nil
        content(PanelUseLabel(
            action: use.current,
            pasteTitle: ClipboardPasteTargetReader<EmptyView>.pasteTitle(for: app),
            isAlternate: use.isOptionHeld
        ))
    }
}

/// Settings' one choice for what Return, Command-1 to 9 and a row's leading control do.
struct PanelUseSettingSection: View {
    @ObservedObject var use: PanelUseState

    var body: some View {
        Section {
            Picker("Return and click", selection: $use.setting) {
                ForEach(PanelUseAction.allCases) { action in
                    Text(action.settingTitle).tag(action)
                }
            }
            .accessibilityIdentifier("settings-use-action")
        } header: {
            Text("Snips and Clipboard")
        } footer: {
            Text("Applies to snips and Clipboard entries. Option uses the other action, and Option-Shift-Return uses plain text. Pasting a snip marks it Done. Without Accessibility access or a previous app, Paste copies instead.")
        }
    }
}
