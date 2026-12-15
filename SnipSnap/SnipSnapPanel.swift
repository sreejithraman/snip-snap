import AppKit
import SnipSnapCore

@MainActor
final class SnipSnapPanel: NSPanel {
    private(set) var restoredSavedFrame = false
    private weak var presentedModalWindow: NSWindow?
    weak var listKeyTarget: PanelListKeyTargetView?
    var canStartClipboardFilter: () -> Bool = { false }

    func setPresentedModalWindow(_ window: NSWindow?) {
        presentedModalWindow = window
    }

    static func make(
        contentViewController: NSViewController,
        frameAutosaveName: NSWindow.FrameAutosaveName?
    ) -> SnipSnapPanel {
        let panel = SnipSnapPanel(
            contentRect: NSRect(origin: .zero, size: AppWindowDefaults.defaultSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.title = String(localized: "Snip Snap")
        panel.isMovableByWindowBackground = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .utilityWindow
        panel.isExcludedFromWindowsMenu = true
        panel.minSize = AppWindowDefaults.minimumSize
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false

        panel.contentViewController = contentViewController
        if let frameAutosaveName {
            panel.restoredSavedFrame = panel.setFrameUsingName(frameAutosaveName, force: true)
        }
        if !panel.restoredSavedFrame {
            panel.setFrame(
                NSRect(origin: panel.frame.origin, size: AppWindowDefaults.defaultSize),
                display: false
            )
        }
        if let frameAutosaveName {
            panel.setFrameAutosaveName(frameAutosaveName)
        }
        return panel
    }

    override var canBecomeKey: Bool { presentedModalWindow == nil }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), handleListKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if let presentedModalWindow {
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                (presentedModalWindow.attachedSheet ?? presentedModalWindow).makeKeyAndOrderFront(nil)
                return
            case .leftMouseUp, .rightMouseUp, .otherMouseUp,
                 .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                 .scrollWheel:
                return
            default:
                break
            }
        }
        if event.type == .keyDown, presentedModalWindow == nil,
           firstResponder === self || firstResponder === contentView,
           event.modifierFlags.intersection([.command, .control, .function]).isEmpty,
           let character = event.charactersIgnoringModifiers?.unicodeScalars.first,
           !CharacterSet.controlCharacters.contains(character), canStartClipboardFilter(),
           let contentView, let field = clipboardFilter(in: contentView) {
            // The tab can mount the filter one turn before SwiftUI moves focus. Let AppKit
            // deliver the original event to its editor, including dead keys and input methods.
            makeFirstResponder(field)
        }
        if handleListKey(event) { return }
        super.sendEvent(event)
    }

    private func clipboardFilter(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEnabled, field.isEditable,
           !field.isHiddenOrHasHiddenAncestor, field.placeholderString == PanelHeaderView.clipboardFilterPrompt {
            return field
        }
        for child in view.subviews {
            if let field = clipboardFilter(in: child) { return field }
        }
        return nil
    }

    private func handleListKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              presentedModalWindow == nil,
              let listKeyTarget else { return false }
        if firstResponder === self, listKeyTarget.acceptsFieldEditor,
           event.charactersIgnoringModifiers == "\u{1B}" {
            return listKeyTarget.handleKeyDown(event)
        }
        guard firstResponder is NSView else { return false }
        if let editor = firstResponder as? NSTextView {
            guard listKeyTarget.acceptsFieldEditor, !editor.hasMarkedText() else { return false }
        }
        return listKeyTarget.handleKeyDown(event)
    }
}
