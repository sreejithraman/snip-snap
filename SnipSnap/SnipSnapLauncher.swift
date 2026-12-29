import AppKit
import SnipSnapPersistence

@main
@MainActor
enum SnipSnapLauncher {
    enum Outcome {
        /// This copy has the library. Without a lock when the lock can't be used.
        case open(OpenLibraryLock?)
        case shownByOpenCopy
        case noAnswer
        case openInOlderVersion(SnipCLIAppInstance)
    }

    private static let showRequest = Notification.Name("world.sree.snipsnap.show-open-copy")
    private static let showAnswer = Notification.Name("world.sree.snipsnap.showed-open-copy")
    private static let rootURL = LocalSnipStorePaths(storeURL: SwiftDataSnipLibrary.defaultStoreURL()).rootDirectory
    private static var libraryLock: OpenLibraryLock?

    /// Runs before the app delegate, which opens the library.
    static func main() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            guard takeLibrary() else { return }
        }
        SnipSnapApp.main()
    }

    private static func takeLibrary() -> Bool {
        while true {
            switch openLibrary(at: rootURL) {
            case .open(let lock):
                libraryLock = lock
                return true
            case .shownByOpenCopy:
                if let instance = SnipCLIRequestStore.lastAppInstance(rootURL: rootURL) { activate(instance) }
                return false
            case .noAnswer:
                explainNoAnswer()
                return false
            case .openInOlderVersion(let instance):
                showOlderVersion(instance)
                if isOpen(instance) { return false }
            }
        }
    }

    /// Takes the library, or has the copy that holds it show its panel. That copy can quit at any point
    /// while this one waits, and then this one takes over.
    ///
    /// `answerLimit` is how long a healthy copy can be too busy to answer. `launchOrQuitLimit` applies
    /// while no copy is recorded as open, because one that is starting or quitting answers later or never.
    static func openLibrary(
        at rootURL: URL, answerLimit: Duration = .seconds(10), launchOrQuitLimit: Duration = .seconds(30),
        isOpen: @MainActor (SnipCLIAppInstance) -> Bool = SnipSnapLauncher.isOpen
    ) -> Outcome {
        @MainActor final class Answer { var hasArrived = false }
        let answer = Answer()
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: showAnswer, object: rootURL.path, queue: nil
        ) { _ in
            MainActor.assumeIsolated { answer.hasArrived = true }
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }
        func openCopy() -> SnipCLIAppInstance? {
            SnipCLIRequestStore.lastAppInstance(rootURL: rootURL).flatMap { isOpen($0) ? $0 : nil }
        }
        let start = ContinuousClock.now
        var nextRequest = start
        while true {
            switch OpenLibraryLock.attempt(rootURL: rootURL) {
            case .unavailable: return .open(nil)
            case .locked(let lock):
                // A copy that just ended can still be listed for a moment. An older version stays.
                let deadline = ContinuousClock.now + .seconds(1)
                while let copy = openCopy() {
                    guard ContinuousClock.now < deadline else { return .openInOlderVersion(copy) }
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                }
                return .open(lock)
            case .heldByAnotherCopy: break
            }
            // Checked after the lock, so a copy that answered and then quit doesn't leave none open.
            if answer.hasArrived { return .shownByOpenCopy }
            let now = ContinuousClock.now
            guard now < start + (openCopy() == nil ? launchOrQuitLimit : answerLimit) else { return .noAnswer }
            if now >= nextRequest {
                // Asked again because a request can be dropped, or come before the other copy listens.
                post(showRequest, rootPath: rootURL.path)
                nextRequest = now + .seconds(1)
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    /// Answers when `show` returns true.
    static func answerRequestsToShow(
        rootPath: String = rootURL.path, _ show: @escaping @MainActor @Sendable () -> Bool
    ) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: showRequest, object: rootPath, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard show() else { return }
                post(showAnswer, rootPath: rootPath)
            }
        }
    }

    private static func post(_ name: Notification.Name, rootPath: String) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: rootPath, userInfo: nil, deliverImmediately: true
        )
    }

    static func isOpen(_ instance: SnipCLIAppInstance) -> Bool {
        // macOS can keep listing a killed app for seconds after it's gone.
        guard instance.pid != ProcessInfo.processInfo.processIdentifier,
              kill(instance.pid, 0) == 0 || errno == EPERM,
              let app = NSRunningApplication(processIdentifier: instance.pid) else { return false }
        return !app.isTerminated && app.launchDate == instance.launchDate
    }

    private static func activate(_ instance: SnipCLIAppInstance) {
        guard isOpen(instance) else { return }
        NSRunningApplication(processIdentifier: instance.pid)?.activate()
    }

    /// An older version doesn't answer requests, but its own command can show its panel.
    private static func showOlderVersion(_ instance: SnipCLIAppInstance) {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: instance.applicationPath)
            .appendingPathComponent("Contents/MacOS/snipsnap")
        command.arguments = ["app", "show"]
        command.environment = ProcessInfo.processInfo.environment.merging(["SNIP_SNAP_CLI_NO_LAUNCH": "1"]) { $1 }
        command.standardOutput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        if (try? command.run()) != nil { command.waitUntilExit() }
        activate(instance)
    }

    private static func explainNoAnswer() {
        // Without this, VoiceOver can't read the message and quitting doesn't close it.
        NSApplication.shared.finishLaunching()
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "Snip Snap is already open but isn’t responding")
        alert.informativeText = String(
            localized: "Wait a moment and try again. If that doesn’t help, force quit it, then open Snip Snap again."
        )
        alert.addButton(withTitle: String(localized: "OK"))
        // An app opened in the background would show it behind the front app's windows.
        alert.window.level = .floating
        alert.runModal()
    }
}
