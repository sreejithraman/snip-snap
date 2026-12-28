import AppKit

enum AppWindowDefaults {
    static let effectGutter: CGFloat = 24
    static let defaultContentSize = CGSize(width: 382, height: 452)
    static let minimumContentSize = CGSize(width: 340, height: 420)
    static let defaultSize = windowSize(for: defaultContentSize)
    static let minimumSize = windowSize(for: minimumContentSize)
    static let frameAutosaveName = NSWindow.FrameAutosaveName("Panel")

    static func windowSize(for contentSize: CGSize) -> CGSize {
        CGSize(
            width: contentSize.width + effectGutter * 2,
            height: contentSize.height + effectGutter * 2
        )
    }
}

#if DEBUG
/// Registers no global shortcuts.
@MainActor
final class InactiveHotKeyManager: GlobalHotKeyManaging {
    func register(configuration: GlobalShortcutConfiguration) {}
    func unregister() {}
}

/// Opens a Dev build's panel on one chosen display without taking focus.
@MainActor
enum BackgroundPanelLaunch {
    static func requestedDisplayID(
        in environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CGDirectDisplayID? {
        environment["SNIP_SNAP_BACKGROUND_DISPLAY_ID"].map { CGDirectDisplayID($0) ?? kCGNullDirectDisplay }
    }

    static func panelFrame(
        size: CGSize,
        displayID: CGDirectDisplayID,
        visibleFrames: [CGDirectDisplayID: CGRect] = connectedVisibleFrames()
    ) -> CGRect? {
        guard let bounds = visibleFrames[displayID] else { return nil }
        return CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private static func connectedVisibleFrames() -> [CGDirectDisplayID: CGRect] {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.reduce(into: [:]) { frames, screen in
            guard let id = screen.deviceDescription[key] as? CGDirectDisplayID else { return }
            frames[id] = screen.visibleFrame
        }
    }
}
#endif
