import AppKit
import SwiftUI

enum AppWindowDefaults {
    static let effectGutter: CGFloat = 24
    static let defaultContentSize = CGSize(width: 382 + PanelRailMetrics.pageInset, height: 452)
    static let minimumContentSize = CGSize(width: 340 + PanelRailMetrics.pageInset, height: 420)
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

/// Shows feedback that floats apart from the panel, near the bottom of a screen.
@MainActor
struct FloatingPanelPlacement {
    static let activeScreen = FloatingPanelPlacement(isBackgroundLaunch: false) { NSScreen.main?.visibleFrame }

    let isBackgroundLaunch: Bool
    let visibleFrame: () -> CGRect?

    func show(_ panel: NSPanel, repositioning: Bool = true) {
        let bounds = visibleFrame()
        // macOS moves windows to another screen when theirs disconnects.
        if isBackgroundLaunch, bounds == nil {
            panel.orderOut(nil)
            return
        }
        if repositioning, let bounds {
            panel.setFrameOrigin(NSPoint(x: bounds.midX - panel.frame.width / 2, y: bounds.minY + 36))
        }
        panel.orderFrontRegardless()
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
    struct ScreenCaptureUnavailable: LocalizedError {
        let errorDescription: String? = "Screen capture is unavailable in a background launch."
    }

    nonisolated static func requestedDisplayID(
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

    static func floatingPanels(on displayID: CGDirectDisplayID) -> FloatingPanelPlacement {
        FloatingPanelPlacement(isBackgroundLaunch: true) { connectedVisibleFrames()[displayID] }
    }

    private static func connectedVisibleFrames() -> [CGDirectDisplayID: CGRect] {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.reduce(into: [:]) { frames, screen in
            guard let id = screen.deviceDescription[key] as? CGDirectDisplayID else { return }
            frames[id] = screen.visibleFrame
        }
    }
}

/// Moves a window that SwiftUI opens itself to the background display. It stays invisible until then.
struct BackgroundWindowPlacement: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { PlacementView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class PlacementView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let displayID = BackgroundPanelLaunch.requestedDisplayID() else { return }
            window.alphaValue = 0
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                window.setFrameAutosaveName("")
                guard let frame = BackgroundPanelLaunch.panelFrame(size: window.frame.size, displayID: displayID) else {
                    window.close()
                    return
                }
                window.setFrame(frame, display: true)
                window.alphaValue = 1
            }
        }
    }
}
#endif
