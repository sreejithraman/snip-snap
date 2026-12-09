import XCTest
import SnipSnapCore
import Foundation
@testable import SnipSnap

class StoreBackedTestCase: XCTestCase {
    @MainActor
    func defaults() -> UserDefaults {
        let suite = "Snip SnapTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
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

/// Records the coordinator's focus requests instead of moving focus between apps.
@MainActor
final class ApplicationActivationRecorder {
    enum Request: Equatable {
        case snipSnap
        case application(pid_t)
    }

    private(set) var requests: [Request] = []

    var activation: ApplicationActivation {
        ApplicationActivation(
            activateSnipSnap: { [weak self] in self?.requests.append(.snipSnap) },
            activate: { [weak self] in self?.requests.append(.application($0.processIdentifier)) }
        )
    }
}
