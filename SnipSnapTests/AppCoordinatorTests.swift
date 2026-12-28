import XCTest
import SnipSnapCore
import AppKit
import ApplicationServices
@testable import SnipSnap
@testable import SnipSnapPersistence

final class AppCoordinatorTests: StoreBackedTestCase {
    /// A coordinator over a JSON-backed model, sharing one fresh defaults suite, before accessibility is trusted.
    @MainActor
    func untrustedCoordinator() throws -> (model: AppModel, coordinator: AppCoordinator) {
        let suite = defaults()
        let model = AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: suite)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: suite),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        return (model, coordinator)
    }

    /// A coordinator that falls back to the test host's standard defaults reads a stored main action
    /// and accessibility setup and writes them back; in an Xcode run they are the installed app's own.
    func testEveryTestCoordinatorKeepsItsSettingsOutOfStandardDefaults() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "No test sources at \(directory.path)")
        let call = try Regex(#"\bAppCoordinator\("#)
        var unisolated: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for match in source.matches(of: call) {
                var depth = 1
                var end = match.range.upperBound
                while depth > 0, end < source.endIndex {
                    switch source[end] {
                    case "(": depth += 1
                    case ")": depth -= 1
                    default: break
                    }
                    end = source.index(after: end)
                }
                if !source[match.range.upperBound..<end].contains("accessibilitySetupDefaults:") {
                    let line = source[..<match.range.lowerBound].count(where: { $0 == "\n" }) + 1
                    unisolated.append("\(file.lastPathComponent):\(line)")
                }
            }
        }
        XCTAssertEqual(unisolated, [], "Pass accessibilitySetupDefaults: isolatedDefaults()")
    }
}

@MainActor
struct MountedAccessibility {
    private let root: NSView
    private let window: AXUIElement

    init(root: NSView) throws {
        self.root = root
        let nativeWindow = try XCTUnwrap(root.window)
        let identifier = "mounted-test-window-\(UUID())"
        nativeWindow.setAccessibilityIdentifier(identifier)
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let windows = Self.attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] ?? []
        window = try XCTUnwrap(windows.first {
            Self.attribute(kAXIdentifierAttribute, of: $0) as? String == identifier
        })
    }

    func button(identifier: String, label: String? = nil) async throws -> AXUIElement {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            root.layoutSubtreeIfNeeded()
            if let button = findButton(identifier: identifier, label: label, in: window) {
                return button
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(
            findButton(identifier: identifier, label: label, in: window),
            "Missing mounted accessibility button \(identifier) with label \(label ?? "<any>")"
        )
    }

    func press(_ button: AXUIElement) -> Bool {
        AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    private func findButton(
        identifier: String, label: String?, in element: AXUIElement
    ) -> AXUIElement? {
        if Self.attribute(kAXIdentifierAttribute, of: element) as? String == identifier,
           Self.attribute(kAXRoleAttribute, of: element) as? String == kAXButtonRole,
           label == nil || Self.attribute(kAXDescriptionAttribute, of: element) as? String == label {
            return element
        }
        let children = Self.attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
        for child in children {
            if let button = findButton(identifier: identifier, label: label, in: child) {
                return button
            }
        }
        return nil
    }

    // The AX client entry point includes SwiftUI virtual nodes omitted by direct AppKit getters.
    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }
}

@MainActor
extension MountedAccessibility {
    /// Every button in the window with this label, in accessibility order.
    func buttons(label: String) -> [AXUIElement] {
        root.layoutSubtreeIfNeeded()
        func matches(in element: AXUIElement) -> [AXUIElement] {
            let isMatch = Self.attribute(kAXRoleAttribute, of: element) as? String == kAXButtonRole
                && Self.attribute(kAXDescriptionAttribute, of: element) as? String == label
            let children = Self.attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
            return (isMatch ? [element] : []) + children.flatMap(matches)
        }
        return matches(in: window)
    }

    func value(of element: AXUIElement) -> String? {
        (Self.attribute(kAXValueAttribute, of: element) as? String)
            ?? (Self.attribute(kAXValueDescriptionAttribute, of: element) as? String)
    }
}

@MainActor
func waitForTransition(
    within timeout: Duration = .seconds(10), until condition: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}
