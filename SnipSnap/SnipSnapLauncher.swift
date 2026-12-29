import AppKit
import SnipSnapPersistence

@main
@MainActor
enum SnipSnapLauncher {
    enum Answer {
        case shown
        /// The other copy ended without answering.
        case closed
        case silence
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

    /// False when another copy has the library, once that copy shows its panel or the user knows why not.
    private static func takeLibrary() -> Bool {
        while true {
            switch OpenLibraryLock.take(rootURL: rootURL, isRunning: isOpen) {
            case .opened(let lock):
                libraryLock = lock
                return true
            case .unavailable:
                return true
            case .openInOlderVersion(let instance):
                showOlderVersion(instance)
                return false
            case .openElsewhere(let instance?):
                NSRunningApplication(processIdentifier: instance.pid)?.activate()
                // A healthy copy answers late while its main thread is busy.
                switch askToShow(rootPath: rootURL.path, waitingAtMost: .seconds(10), isOpen: { isOpen(instance) }) {
                case .shown: return false
                case .closed: continue
                case .silence: break
                }
                explainNoAnswer()
                return false
            case .openElsewhere(nil):
                explainNoAnswer()
                return false
            }
        }
    }

    /// Answers when `show` returns true.
    static func answerRequestsToShow(
        rootPath: String = rootURL.path, _ show: @escaping @MainActor @Sendable () -> Bool
    ) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: showRequest, object: rootPath, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                guard show() else { return }
                post(showAnswer, rootPath: rootPath)
            }
        }
    }

    static func askToShow(rootPath: String, waitingAtMost limit: Duration, isOpen: () -> Bool) -> Answer {
        @MainActor final class Reply { var hasArrived = false }
        let reply = Reply()
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: showAnswer, object: rootPath, queue: .main
        ) { _ in
            MainActor.assumeIsolated { reply.hasArrived = true }
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }
        post(showRequest, rootPath: rootPath)
        let deadline = ContinuousClock.now + limit
        while !reply.hasArrived {
            guard isOpen() else { return .closed }
            guard ContinuousClock.now < deadline else { return .silence }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return .shown
    }

    private static func post(_ name: Notification.Name, rootPath: String) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: rootPath, userInfo: nil, deliverImmediately: true
        )
    }

    private static func isOpen(_ instance: SnipCLIAppInstance) -> Bool {
        guard instance.pid != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: instance.pid) else { return false }
        return !app.isTerminated && app.launchDate == instance.launchDate
    }

    /// An older version can't answer, but it shows its panel when opened again.
    private static func showOlderVersion(_ instance: SnipCLIAppInstance) {
        NSRunningApplication(processIdentifier: instance.pid)?.activate()
        // At this copy's own path, opening it could reach this copy instead.
        guard instance.applicationPath != Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        else { return }
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: instance.applicationPath), configuration: NSWorkspace.OpenConfiguration()
        ) { _, _ in opened.signal() }
        _ = opened.wait(timeout: .now() + 5)
    }

    private static func explainNoAnswer() {
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "Snip Snap is already open but isn’t responding")
        alert.informativeText = String(
            localized: "Wait a moment and try again. If that doesn’t help, force quit it, then open Snip Snap again."
        )
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }
}
