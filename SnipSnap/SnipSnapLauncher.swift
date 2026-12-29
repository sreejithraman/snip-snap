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
        /// The lock is free, but an older version that doesn't take it has the library.
        case openInOlderVersion(SnipCLIAppInstance, OpenLibraryLock)
    }

    /// Every copy seen open during this launch. One that withdrew its record still writes until it ends.
    final class SeenCopies { var instances: [SnipCLIAppInstance] = [] }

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
        let seenCopies = SeenCopies()
        while true {
            switch openLibrary(at: rootURL, seenCopies: seenCopies) {
            case .open(let lock):
                libraryLock = lock
                return true
            case .shownByOpenCopy:
                if let instance = SnipCLIRequestStore.lastAppInstance(rootURL: rootURL) { activate(instance) }
                return false
            case .noAnswer:
                explainNoAnswer()
                return false
            case .openInOlderVersion(let instance, let lock):
                // Held meanwhile, so no other copy opens the library while the older version quits.
                switch withExtendedLifetime(lock, { showOlderVersion(instance, at: rootURL) }) {
                case .shown:
                    activate(instance)
                    return false
                case .noAnswer:
                    explainNoAnswer()
                    return false
                case .quit: continue
                }
            }
        }
    }

    /// Takes the library, or has the copy that holds it show its panel. That copy can quit at any point
    /// while this one waits, and then this one takes over.
    ///
    /// `answerLimit` is how long a healthy copy can be too busy to answer. `launchOrQuitLimit` applies
    /// while no copy is recorded as open, because one that is starting or quitting answers later or never.
    static func openLibrary(
        at rootURL: URL, seenCopies: SeenCopies = SeenCopies(),
        answerLimit: Duration = .seconds(10), launchOrQuitLimit: Duration = .seconds(30),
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
            guard let copy = SnipCLIRequestStore.lastAppInstance(rootURL: rootURL), isOpen(copy) else { return nil }
            if !seenCopies.instances.contains(copy) { seenCopies.instances.append(copy) }
            return copy
        }
        let requestID = UUID().uuidString
        var openedCopy: SnipCLIAppInstance?
        var waitingSince = ContinuousClock.now
        var nextRequest = waitingSince
        while true {
            switch OpenLibraryLock.attempt(rootURL: rootURL) {
            case .unavailable: return .open(nil)
            case .locked(let lock):
                if let copy = openCopy() {
                    // A copy that just ended can still be listed for a moment. An older version stays,
                    // unless it's quitting: then it withdraws its record before its last writes.
                    if !wait(atMost: .seconds(1), until: { openCopy() != copy }) {
                        return .openInOlderVersion(copy, lock)
                    }
                    // Another one opened in its place, and may show its panel.
                    if openCopy() != nil { continue }
                }
                guard wait(atMost: launchOrQuitLimit, until: { !seenCopies.instances.contains { isOpen($0) } }) else {
                    return .noAnswer
                }
                // Another older version may have opened meanwhile.
                if openCopy() == nil { return .open(lock) }
                continue
            case .heldByAnotherCopy: break
            }
            let now = ContinuousClock.now
            let copy = openCopy()
            if copy != openedCopy {
                // Each copy gets the whole time to answer, and an answer from an earlier one doesn't count.
                if openedCopy != nil { answer.hasArrived = false }
                if copy != nil { waitingSince = now }
                openedCopy = copy
                nextRequest = now
            }
            if answer.hasArrived, copy != nil || seenCopies.instances.isEmpty { return .shownByOpenCopy }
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
        @MainActor final class Handled { var requestIDs: Set<String> = [] }
        let handled = Handled()
        return DistributedNotificationCenter.default().addObserver(
            forName: showRequest, object: rootPath, queue: nil
        ) { notification in
            let requestID = notification.userInfo?[requestIDKey] as? String
            MainActor.assumeIsolated {
                // A repeat needs an answer too, but must not bring back a panel hidden since.
                if requestID.map(handled.requestIDs.contains) != true {
                    guard show() else { return }
                    if let requestID { handled.requestIDs.insert(requestID) }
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

    enum OlderVersionOutcome { case shown, quit, noAnswer }

    /// An older version doesn't answer requests, but its own command can show its panel.
    static func showOlderVersion(
        _ instance: SnipCLIAppInstance, at rootURL: URL,
        answerLimit: Duration = .seconds(10), quitLimit: Duration = .seconds(30),
        isOpen: @MainActor (SnipCLIAppInstance) -> Bool = SnipSnapLauncher.isOpen
    ) -> OlderVersionOutcome {
        let isRecorded = { SnipCLIRequestStore.lastAppInstance(rootURL: rootURL) == instance }
        let deadline = ContinuousClock.now + answerLimit
        while isRecorded(), isOpen(instance) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: instance.applicationPath)
                .appendingPathComponent("Contents/MacOS/snipsnap")
            process.arguments = ["app", "show"]
            process.environment = ProcessInfo.processInfo.environment.merging(["SNIP_SNAP_CLI_NO_LAUNCH": "1"]) { $1 }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil {
                guard wait(atMost: deadline - ContinuousClock.now, until: { !process.isRunning }) else {
                    process.terminate()
                    break
                }
                if process.terminationStatus == 0, isRecorded(), isOpen(instance) { return .shown }
            }
            // It may not be ready for commands yet.
            guard ContinuousClock.now < deadline else { break }
            _ = wait(atMost: .milliseconds(500)) { !isRecorded() || !isOpen(instance) }
        }
        if isRecorded(), isOpen(instance) { return .noAnswer }
        // It withdrew its record to quit, and still writes until it ends.
        return wait(atMost: quitLimit) { !isOpen(instance) } ? .quit : .noAnswer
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
