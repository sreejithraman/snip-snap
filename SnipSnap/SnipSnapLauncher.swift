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
    private nonisolated static let requestIDKey = "request"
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
                if showOlderVersion(instance) { return false }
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
        let requestID = UUID().uuidString
        var openedCopy: SnipCLIAppInstance?
        var hasSeenOpenCopy = false
        var waitingSince = ContinuousClock.now
        var nextRequest = waitingSince
        while true {
            switch OpenLibraryLock.attempt(rootURL: rootURL) {
            case .unavailable: return .open(nil)
            case .locked(let lock):
                guard let copy = openCopy() else { return .open(lock) }
                // A copy that just ended can still be listed for a moment. An older version stays,
                // unless it's quitting: then it withdraws its record before its last writes.
                let isRecorded = { SnipCLIRequestStore.lastAppInstance(rootURL: rootURL) == copy }
                _ = wait(atMost: .seconds(1)) { !isOpen(copy) || !isRecorded() }
                if isOpen(copy), isRecorded() { return .openInOlderVersion(copy) }
                _ = wait(atMost: launchOrQuitLimit) { !isOpen(copy) }
                return .open(lock)
            case .heldByAnotherCopy: break
            }
            let now = ContinuousClock.now
            let copy = openCopy()
            if copy != openedCopy {
                // Each copy gets the whole time to answer, and an answer from an earlier one doesn't count.
                if openedCopy != nil { answer.hasArrived = false }
                if copy != nil {
                    waitingSince = now
                    hasSeenOpenCopy = true
                }
                openedCopy = copy
                nextRequest = now
            }
            if answer.hasArrived, copy != nil || !hasSeenOpenCopy { return .shownByOpenCopy }
            guard now < waitingSince + (copy == nil ? launchOrQuitLimit : answerLimit) else { return .noAnswer }
            if now >= nextRequest {
                // Asked again because a request can be dropped, or come before the other copy listens.
                post(showRequest, rootPath: rootURL.path, requestID: requestID)
                nextRequest = now + .seconds(1)
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    /// False if `isDone` was still false at the limit.
    private static func wait(atMost limit: Duration, until isDone: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + limit
        while !isDone() {
            guard ContinuousClock.now < deadline else { return false }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return true
    }

    /// Answers when `show` returns true.
    static func answerRequestsToShow(
        rootPath: String = rootURL.path, _ show: @escaping @MainActor @Sendable () -> Bool
    ) -> NSObjectProtocol {
        @MainActor final class Handled { var requestID: String? }
        let handled = Handled()
        return DistributedNotificationCenter.default().addObserver(
            forName: showRequest, object: rootPath, queue: nil
        ) { notification in
            let requestID = notification.userInfo?[requestIDKey] as? String
            MainActor.assumeIsolated {
                // A repeat needs an answer too, but must not bring back a panel hidden since.
                if requestID == nil || requestID != handled.requestID {
                    guard show() else { return }
                    handled.requestID = requestID
                }
                post(showAnswer, rootPath: rootPath)
            }
        }
    }

    private static func post(_ name: Notification.Name, rootPath: String, requestID: String? = nil) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: rootPath, userInfo: requestID.map { [requestIDKey: $0] }, deliverImmediately: true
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
    /// False when that copy quit meanwhile, so this one can open.
    private static func showOlderVersion(_ instance: SnipCLIAppInstance) -> Bool {
        let command = URL(fileURLWithPath: instance.applicationPath).appendingPathComponent("Contents/MacOS/snipsnap")
        let isRecorded = { SnipCLIRequestStore.lastAppInstance(rootURL: rootURL) == instance }
        let deadline = ContinuousClock.now + .seconds(10)
        while isRecorded(), isOpen(instance) {
            let process = Process()
            process.executableURL = command
            process.arguments = ["app", "show"]
            process.environment = ProcessInfo.processInfo.environment.merging(["SNIP_SNAP_CLI_NO_LAUNCH": "1"]) { $1 }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else {
                activate(instance)
                return true
            }
            guard wait(atMost: deadline - ContinuousClock.now, until: { !process.isRunning }) else {
                process.terminate()
                break
            }
            if process.terminationStatus == 0, isRecorded(), isOpen(instance) {
                activate(instance)
                return true
            }
            // It may not be ready for commands yet.
            guard ContinuousClock.now < deadline else { break }
            _ = wait(atMost: .milliseconds(500)) { false }
        }
        if isRecorded(), isOpen(instance) {
            explainNoAnswer()
            return true
        }
        _ = wait(atMost: .seconds(30)) { !isOpen(instance) }
        return false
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
