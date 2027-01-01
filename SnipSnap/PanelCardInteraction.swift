import AppKit
import SwiftUI

@MainActor
struct PanelCardContextMenu {
    let makeMenu: () -> NSMenu
    let onOpen: () -> Void
    let onClose: () -> Void
}

@MainActor
final class PanelCardInteractionController: NSObject, ObservableObject, NSGestureRecognizerDelegate {
    private final class Region {
        weak var view: NSView?
        var clickModifiers: NSEvent.ModifierFlags = []

        init(view: NSView) {
            self.view = view
        }
    }

    private weak var hostView: NSView?
    private weak var selectionArea: NSView?
    private var regions: [UUID: Region] = [:]
    private var onClickAway: () -> Void = {}
    /// AppKit recognizers ignore SwiftUI's disabled state, such as behind the rail's delete prompt.
    private var isEnabled = true

    private lazy var primaryClickRecognizer: NSClickGestureRecognizer = {
        let recognizer = NSClickGestureRecognizer(
            target: self,
            action: #selector(handlePrimaryClick(_:))
        )
        recognizer.buttonMask = 0x1
        recognizer.delaysPrimaryMouseButtonEvents = false
        recognizer.delegate = self
        return recognizer
    }()

    func attach(to hostView: NSView?, selectionArea: NSView? = nil) {
        self.selectionArea = selectionArea ?? hostView
        guard self.hostView !== hostView else { return }
        if let current = self.hostView {
            current.removeGestureRecognizer(primaryClickRecognizer)
        }
        self.hostView = hostView
        guard let hostView else { return }
        hostView.addGestureRecognizer(primaryClickRecognizer)
    }

    func configure(isEnabled: Bool = true, onClickAway: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.onClickAway = onClickAway
    }

    func updateRegion(
        id: UUID,
        view: NSView?
    ) {
        guard let view, view.window != nil else {
            regions.removeValue(forKey: id)
            return
        }
        if let region = regions[id] {
            region.view = view
        } else {
            regions[id] = Region(view: view)
        }
    }

    func recordPrimaryClick(id: UUID, modifiers: NSEvent.ModifierFlags) {
        regions[id]?.clickModifiers = modifiers
    }

    func clickModifiers(for id: UUID) -> NSEvent.ModifierFlags {
        regions[id]?.clickModifiers ?? []
    }

    func removeRegion(id: UUID) {
        regions.removeValue(forKey: id)
    }

    func regionID(atWindowPoint point: NSPoint) -> UUID? {
        region(atWindowPoint: point)?.key
    }

    func clearSelectionIfClickAway(atWindowPoint point: NSPoint) {
        guard let selectionArea,
              Self.visibleFrameInWindow(for: selectionArea).contains(point),
              region(atWindowPoint: point) == nil else { return }
        onClickAway()
    }

    func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer
    ) -> Bool {
        true
    }

    func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldAttemptToRecognizeWith event: NSEvent
    ) -> Bool {
        // Checked at the press, so a click that closes the prompt doesn't count either.
        isEnabled && Self.isPrimaryClick(event: event)
    }

    static func isContextClick(
        buttonNumber: Int,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        buttonNumber == 1 || (buttonNumber == 0 && modifiers.contains(.control))
    }

    static func isContextClick(event: NSEvent) -> Bool {
        guard event.type == .rightMouseDown || event.type == .leftMouseDown else {
            return false
        }
        return isContextClick(
            buttonNumber: event.buttonNumber,
            modifiers: event.modifierFlags
        )
    }

    static func isPrimaryClick(
        buttonNumber: Int,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        buttonNumber == 0 && !modifiers.contains(.control)
    }

    static func isPrimaryClick(event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown else { return false }
        return isPrimaryClick(
            buttonNumber: event.buttonNumber,
            modifiers: event.modifierFlags
        )
    }

    @objc
    private func handlePrimaryClick(_ recognizer: NSClickGestureRecognizer) {
        guard recognizer.state == .ended,
              let hostView else { return }
        let point = hostView.convert(recognizer.location(in: hostView), to: nil)
        clearSelectionIfClickAway(atWindowPoint: point)
    }

    private func region(atWindowPoint point: NSPoint) -> Dictionary<UUID, Region>.Element? {
        regions = regions.filter { $0.value.view?.window != nil }
        return regions.first { _, region in
            guard let view = region.view else { return false }
            return Self.visibleFrameInWindow(for: view).contains(point)
        }
    }

    static func visibleFrameInWindow(for view: NSView) -> NSRect {
        var frame = view.convert(view.bounds, to: nil)
        var ancestor = view.superview
        while let current = ancestor, !frame.isNull {
            frame = frame.intersection(current.convert(current.bounds, to: nil))
            ancestor = current.superview
        }
        return frame
    }
}

struct PanelCardInteractionHost: NSViewRepresentable {
    let controller: PanelCardInteractionController
    let onClickAway: () -> Void

    func makeNSView(context: Context) -> PanelCardInteractionHostView {
        PanelCardInteractionHostView(
            controller: controller,
            isEnabled: context.environment.isEnabled,
            onClickAway: onClickAway
        )
    }

    func updateNSView(_ nsView: PanelCardInteractionHostView, context: Context) {
        nsView.configure(isEnabled: context.environment.isEnabled, onClickAway: onClickAway)
    }

    static func dismantleNSView(_ nsView: PanelCardInteractionHostView, coordinator: ()) {
        nsView.detach()
    }
}

@MainActor
final class PanelCardInteractionHostView: NSView {
    private let controller: PanelCardInteractionController

    init(
        controller: PanelCardInteractionController,
        isEnabled: Bool = true,
        onClickAway: @escaping () -> Void
    ) {
        self.controller = controller
        super.init(frame: .zero)
        configure(isEnabled: isEnabled, onClickAway: onClickAway)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller.attach(to: window?.contentView, selectionArea: self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func configure(isEnabled: Bool = true, onClickAway: @escaping () -> Void) {
        controller.configure(isEnabled: isEnabled, onClickAway: onClickAway)
    }

    func detach() {
        controller.attach(to: nil)
    }
}

struct PanelCardInteractionRegion: NSViewRepresentable {
    let controller: PanelCardInteractionController
    let id: UUID
    let contextMenu: PanelCardContextMenu?

    func makeNSView(context: Context) -> PanelCardInteractionRegionView {
        PanelCardInteractionRegionView(
            controller: controller,
            id: id,
            contextMenu: contextMenu
        )
    }

    func updateNSView(_ nsView: PanelCardInteractionRegionView, context: Context) {
        nsView.configure(contextMenu: contextMenu)
    }

    static func dismantleNSView(_ nsView: PanelCardInteractionRegionView, coordinator: ()) {
        nsView.removeFromController()
    }
}

@MainActor
final class PanelCardInteractionRegionView: NSView {
    private let controller: PanelCardInteractionController
    let id: UUID
    private(set) var contextMenu: PanelCardContextMenu?

    init(
        controller: PanelCardInteractionController,
        id: UUID,
        contextMenu: PanelCardContextMenu?
    ) {
        self.controller = controller
        self.id = id
        self.contextMenu = contextMenu
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(contextMenu: PanelCardContextMenu?) {
        self.contextMenu = contextMenu
        updateController()
    }

    override func layout() {
        super.layout()
        updateController()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateController()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil,
              let event = NSApp.currentEvent else { return nil }
        if PanelCardInteractionController.isPrimaryClick(event: event) {
            controller.recordPrimaryClick(id: id, modifiers: event.modifierFlags)
        }
        return contextMenu != nil && PanelCardInteractionController.isContextClick(event: event) ? self : nil
    }

    override func rightMouseDown(with event: NSEvent) {
        showContextMenu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard PanelCardInteractionController.isContextClick(event: event) else {
            super.mouseDown(with: event)
            return
        }
        showContextMenu(for: event)
    }

    func removeFromController() {
        controller.removeRegion(id: id)
    }

    private func showContextMenu(for event: NSEvent) {
        guard let contextMenu else { return }
        let menu = contextMenu.makeMenu()
        guard !menu.items.isEmpty else { return }
        contextMenu.onOpen()
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        contextMenu.onClose()
    }

    private func updateController() {
        controller.updateRegion(
            id: id,
            view: window == nil ? nil : self
        )
    }
}

@MainActor
final class PanelContextMenuActionItem: NSMenuItem {
    private let handler: () -> Void

    init(
        title: String,
        isEnabled: Bool = true,
        handler: @escaping () -> Void
    ) {
        self.handler = handler
        super.init(
            title: title,
            action: #selector(performHandler),
            keyEquivalent: ""
        )
        target = self
        self.isEnabled = isEnabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func performHandler() {
        handler()
    }
}

@MainActor
extension NSMenu {
    func addPanelAction(
        _ title: String,
        isEnabled: Bool = true,
        systemImage: String? = nil,
        image: NSImage? = nil,
        isDestructive: Bool = false,
        shortcut: PanelRowShortcut? = nil,
        handler: @escaping () -> Void
    ) {
        autoenablesItems = false
        let item = PanelContextMenuActionItem(
            title: title,
            isEnabled: isEnabled,
            handler: handler
        )
        if let shortcut {
            item.keyEquivalent = shortcut.keyEquivalent
            item.keyEquivalentModifierMask = shortcut.modifiers
        }
        if let image {
            item.image = image
        } else if let systemImage {
            item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
        }
        if isDestructive {
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.foregroundColor: NSColor.systemRed]
            )
            item.image = item.image?.withSymbolConfiguration(
                NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            )
        }
        addItem(item)
    }

    func addPanelSubmenu(_ title: String, systemImage: String? = nil, build: (NSMenu) -> Void) {
        let submenu = NSMenu(title: title)
        submenu.font = AppTypography.nativeFont(size: NSFont.systemFontSize)
        submenu.autoenablesItems = false
        build(submenu)

        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let systemImage {
            item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
        }
        item.submenu = submenu
        addItem(item)
    }
}
