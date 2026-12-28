import XCTest
import AppKit
import SnipSnapCore
import Foundation
@testable import SnipSnap

extension XCTestCase {
    /// An empty defaults suite of the test's own, removed when the test ends.
    ///
    /// Give one to every `AppCoordinator` as `accessibilitySetupDefaults`. Its default,
    /// `.standard`, is the test host's domain, which outlives the run and, in an Xcode run,
    /// is the installed app's own: a test would read a stored main action and accessibility
    /// setup, and write them back.
    @MainActor
    func isolatedDefaults() -> UserDefaults {
        let suite = "Snip SnapTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }
}

class StoreBackedTestCase: XCTestCase {
    @MainActor
    func defaults() -> UserDefaults {
        isolatedDefaults()
    }

    func storeURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("snips.json")
    }
}

/// A real key window in the background test host takes the user's keyboard,
/// so tests that need one run only on CI.
func skipUnlessCIForRealKeyWindow() throws {
    guard ProcessInfo.processInfo.environment["CI"] == "true" else {
        throw XCTSkip("Needs a real key window, which takes keyboard focus; runs on CI only.")
    }
}

/// Fails any test that takes the keyboard or brings the test host to the front, so a local run never
/// interrupts whoever is using the Mac. XCTest creates it as the test bundle's principal class.
/// CI has nobody to interrupt, and some tests there need a real key window.
@objc(KeyboardFocusGuard)
final class KeyboardFocusGuard: NSObject, XCTestObservation {
    nonisolated(unsafe) static var isEnforced = ProcessInfo.processInfo.environment["CI"] != "true"
    private var runningTest: XCTestCase?

    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
        for name in [NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(focusTaken), name: name, object: nil)
        }
    }

    func testCaseWillStart(_ testCase: XCTestCase) { runningTest = testCase }

    func testCaseDidFinish(_ testCase: XCTestCase) { runningTest = nil }

    @objc private func focusTaken(_ notification: Notification) {
        guard Self.isEnforced else { return }
        runningTest?.record(XCTIssue(
            type: .assertionFailure,
            compactDescription: "This test took keyboard focus (\(notification.name.rawValue)). "
                + "Use a window that can't become key, or skipUnlessCIForRealKeyWindow()."
        ))
    }
}

enum StubHotKeyError: Error {
    case registration
}

@MainActor
final class StubGlobalHotKeyManager: GlobalHotKeyManaging {
    private let error: Error?
    private(set) var registeredConfigurations: [GlobalShortcutConfiguration] = []
    private(set) var unregisterCount = 0

    init(error: Error? = nil) {
        self.error = error
    }

    func register(configuration: GlobalShortcutConfiguration) throws {
        registeredConfigurations.append(configuration)
        if let error { throw error }
    }

    func unregister() {
        unregisterCount += 1
    }
}

/// Reports a fixed app in front and records the coordinator's focus requests
/// instead of moving focus between apps.
@MainActor
final class ApplicationFocusRecorder {
    enum Request: Equatable {
        case snipSnap
        case application(pid_t)
    }

    private let frontmostApplication: NSRunningApplication?
    private(set) var requests: [Request] = []

    init(frontmostApplication: NSRunningApplication?) {
        self.frontmostApplication = frontmostApplication
    }

    var focus: ApplicationFocus {
        ApplicationFocus(
            frontmostApplication: { [frontmostApplication] in frontmostApplication },
            activateSnipSnap: { [weak self] in self?.requests.append(.snipSnap) },
            activate: { [weak self] in self?.requests.append(.application($0.processIdentifier)) }
        )
    }
}
