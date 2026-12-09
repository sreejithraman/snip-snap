import XCTest
import SnipSnapCore
import AppKit
@testable import SnipSnap
@testable import SnipSnapPersistence

// SwiftUI may still resolve Transferable metadata after this test returns.
// Keep its host alive until the short-lived test process exits.
@MainActor
var processLifetimePanelSearchWindows: [NSWindow] = []

final class PanelTests: StoreBackedTestCase {
    /// Lays out `host` until `condition` holds, for up to two seconds.
    // `@nonobjc`: as an internal async XCTestCase method, emit-module rejects the non-escaping `condition`.
    @MainActor @nonobjc
    func layOut(_ host: NSView, until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            host.layoutSubtreeIfNeeded()
            if condition() { return true }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    override func setUp() {
        super.setUp()
        if name.contains("LargePromptTextDoesNotStallSavedSnipCardOrPanelLayout") {
            executionTimeAllowance = 15
        }
    }

    @MainActor
    func testMacApplicationBootstrapUsesSwiftDataForSavedSnipCommands() async throws {
        let supportRoot = try storeURL().deletingLastPathComponent()
        let storeURL = LocalSnipStorePaths(rootDirectory: supportRoot).swiftDataStoreURL
        let opened = MacLocalSnipLibraryBootstrap.open(storeURL: storeURL)
        XCTAssertNil(opened.errorMessage)
        let defaultsName = "SnipSnapSwiftDataWiring-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: defaultsName) }
        let clipboardURL = supportRoot.appendingPathComponent("clipboard.json")
        let clipboard = ClipboardHistory(
            pasteboard: NSPasteboard(name: .init("SnipSnapSwiftDataWiring-\(UUID().uuidString)")),
            defaults: defaults,
            storeURL: clipboardURL
        )
        let model = AppModel(
            library: opened.library,
            defaults: defaults,
            clipboardHistory: clipboard,
            initialError: opened.errorMessage
        )
        await model.reload()
        XCTAssertEqual(model.snips, [])

        let added = await model.add(content: "After open", origin: .quickEntry)
        XCTAssertTrue(added)
        let reopened = MacLocalSnipLibraryBootstrap.open(storeURL: storeURL)
        XCTAssertNil(reopened.errorMessage)
        let snapshot = await reopened.library.snapshot(sortedBy: .chronological)
        XCTAssertEqual(snapshot.snips.map(\.content), ["After open"])
    }

    @MainActor
    func mouseEvent(
        _ type: NSEvent.EventType,
        at location: CGPoint,
        in window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type,
                location: location,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: type == .leftMouseDragged ? 0 : 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )
        )
    }

    @MainActor
    func findTextField(
        in view: NSView?,
        placeholder: String? = nil
    ) -> NSTextField? {
        guard let view else { return nil }
        if let textField = view as? NSTextField,
           placeholder == nil || textField.placeholderString == placeholder {
            return textField
        }
        for subview in view.subviews {
            if let textField = findTextField(in: subview, placeholder: placeholder) {
                return textField
            }
        }
        return nil
    }

    @MainActor
    func waitForTextField(
        in view: NSView?,
        placeholder: String? = nil,
        timeout: TimeInterval = 1
    ) -> NSTextField? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let textField = findTextField(in: view, placeholder: placeholder) {
                return textField
            }
            RunLoop.main.run(
                until: min(deadline, Date().addingTimeInterval(0.01))
            )
        }
        return findTextField(in: view, placeholder: placeholder)
    }
}
