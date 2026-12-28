import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Clicking Next must leave the insertion point in the destination app.
@MainActor
final class ClipboardSequencePanel: NSPanel {
    static let advanceKey = ShortcutKeyChord(keyCode: kVK_Return, modifiers: controlKey | cmdKey, keyLabel: "↩")
    private let settings: ShortcutSettings
    private let placement: FloatingPanelPlacement
    private(set) var shortcut: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var onAdvance: (() -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(settings: ShortcutSettings, placement: FloatingPanelPlacement = .activeScreen) {
        self.settings = settings
        self.placement = placement
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 64),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true
        )
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        level = .statusBar
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    func show(completed: Int, total: Int, destination: NSRunningApplication?,
              advance: @escaping () -> Void, cancel: @escaping () -> Void) {
        onAdvance = advance
        if completed == 1, !placement.isBackgroundLaunch { installShortcut() }
        let paste = destination != nil
        let hasShortcut = shortcut != nil
        let detail = destination?.localizedName ?? (paste ? String(localized: "Previous app") : String(localized: "Use ⌘V to paste"))
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let view = HStack(spacing: SnipSnapSpacing.relatedContent) {
            VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent / 2) {
                Text(paste ? "Next \(completed + 1) of \(total)" : "Copied \(completed) of \(total)")
                    .appFont(.headline)
                Text(detail)
                    .appFont(.subheadline)
                    .foregroundStyle(SnipSnapColors.clipboardSequenceDetail)
                    .lineLimit(1)
                    .help(detail)
            }
            .layoutPriority(-1)
            Spacer(minLength: 0)
            Button("Cancel", action: cancel)
                .buttonStyle(.borderless)
                .foregroundStyle(SnipSnapColors.textPrimary)
            Button(action: advance) {
                HStack {
                    Text(paste ? "Paste Next" : "Copy Next")
                    if hasShortcut { Text("⌃⌘↩").appFont(.caption) }
                }
            }
            .buttonStyle(ClipboardControlStyle(primary: true))
            .accessibilityIdentifier("clipboard-next")
        }
        .padding(.horizontal, SnipSnapSpacing.paneContentInset)
        .frame(width: frame.width, height: frame.height)
        .background(SnipSnapColors.clipboardGlassBacking, in: shape)
        .panelGlassSurface(in: shape)
        contentView = NSHostingView(rootView: view)
        // Later steps keep the position the user dragged it to.
        placement.show(self, repositioning: completed == 1)
    }

    func hide() {
        onAdvance = nil
        orderOut(nil)
    }

    override func close() {
        hide()
        if let shortcut { UnregisterEventHotKey(shortcut) }
        if let handler { RemoveEventHandler(handler) }
        shortcut = nil
        handler = nil
        super.close()
    }

    static func canUseShortcut(in settings: ShortcutSettings) -> Bool {
        !ShortcutRecordingState.isActive &&
            !GlobalHotKeyAction.allCases.contains { settings.configuration.trigger(for: $0).chord == advanceKey } &&
            !AppShortcutAction.allCases.contains { settings.chord(for: $0) == advanceKey }
    }

    // Register only for the active sequence. The button also works when this shortcut is taken.
    private func installShortcut() {
        guard Self.canUseShortcut(in: settings) else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let identifier = EventHotKeyID(signature: 0x534E5854, id: 0x534E5854)
        let status = InstallEventHandler(
            GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                let result = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key
                )
                guard result == noErr, key.signature == 0x534E5854, key.id == 0x534E5854 else {
                    return OSStatus(eventNotHandledErr)
                }
                let panel = Unmanaged<ClipboardSequencePanel>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated {
                    if ClipboardSequencePanel.canUseShortcut(in: panel.settings) { panel.onAdvance?() }
                }
                return noErr
            }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard status == noErr else { return }
        let registered = RegisterEventHotKey(
            Self.advanceKey.keyCode, Self.advanceKey.modifiers, identifier, GetApplicationEventTarget(), 0, &shortcut
        )
        if registered != noErr, let handler {
            RemoveEventHandler(handler)
            self.handler = nil
            shortcut = nil
        }
    }
}
