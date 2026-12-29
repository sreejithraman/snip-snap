import AppKit
import SnipSnapPersistence
import XCTest
@testable import SnipSnap

/// The open copy is this process too: a second attempt at the lock fails even in the same process.
final class SnipSnapLauncherTests: XCTestCase {
    private let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnipSnapLauncherTests-\(UUID().uuidString)", isDirectory: true)
    @MainActor private var observers: [NSObjectProtocol] = []

    @MainActor
    private final class OpenCopy {
        var lock: OpenLibraryLock?
        var requests = 0

        init(rootURL: URL) {
            guard case .locked(let lock) = OpenLibraryLock.attempt(rootURL: rootURL) else {
                XCTFail("The library is free")
                return
            }
            self.lock = lock
        }
    }

    @MainActor
    private final class Listing {
        var includesTheCopy = true
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            observers.forEach(DistributedNotificationCenter.default().removeObserver)
            observers = []
        }
        try? FileManager.default.removeItem(at: rootURL)
    }

    @MainActor
    func testTheOpenCopyIsShown() {
        let copy = OpenCopy(rootURL: rootURL)
        answer { copy.requests += 1; return true }

        guard case .shownByOpenCopy = SnipSnapLauncher.openLibrary(at: rootURL) else {
            return XCTFail("The open copy answered")
        }
        XCTAssertEqual(copy.requests, 1)
    }

    @MainActor
    func testACopyThatStartsListeningLateIsAskedAgain() {
        let copy = OpenCopy(rootURL: rootURL)
        after(0.5) { self.answer { copy.requests += 1; return true } }

        guard case .shownByOpenCopy = SnipSnapLauncher.openLibrary(at: rootURL) else {
            return XCTFail("The open copy answered")
        }
        XCTAssertEqual(copy.requests, 1)
    }

    @MainActor
    func testAFrozenCopyIsReported() {
        let copy = OpenCopy(rootURL: rootURL)
        recordOpenCopy()
        answer(at: rootURL.appendingPathComponent("another library")) { true }

        guard case .noAnswer = SnipSnapLauncher.openLibrary(
            at: rootURL, answerLimit: .milliseconds(300), isOpen: { _ in true }
        ) else { return XCTFail("Nothing answered") }
        withExtendedLifetime(copy) {}
    }

    @MainActor
    func testACopyThatIsStuckQuittingIsReported() {
        let copy = OpenCopy(rootURL: rootURL)

        guard case .noAnswer = SnipSnapLauncher.openLibrary(
            at: rootURL, answerLimit: .seconds(60), launchOrQuitLimit: .milliseconds(300)
        ) else { return XCTFail("Nothing answered") }
        withExtendedLifetime(copy) {}
    }

    /// The new copy arrives just before the old one starts to quit, which then takes longer than an answer may.
    @MainActor
    func testASlowQuitThatStartsWhileWaitingEndsWithTheLibraryOpen() {
        let copy = OpenCopy(rootURL: rootURL)
        recordOpenCopy()
        answer { copy.requests += 1; return false }
        after(1) { copy.lock = nil }

        guard case .open(.some) = SnipSnapLauncher.openLibrary(
            at: rootURL, answerLimit: .milliseconds(300), isOpen: { _ in copy.requests == 0 }
        ) else { return XCTFail("The old copy quit") }
    }

    @MainActor
    func testACopyThatAnswersAndThenQuitsLeavesTheLibraryOpen() {
        let copy = OpenCopy(rootURL: rootURL)
        answer { copy.lock = nil; return true }

        guard case .open(.some) = SnipSnapLauncher.openLibrary(at: rootURL) else {
            return XCTFail("The old copy quit")
        }
    }

    @MainActor
    func testAnOlderVersionIsNoticedWithoutTheLock() {
        recordOpenCopy()

        guard case .openInOlderVersion(let instance) = SnipSnapLauncher.openLibrary(
            at: rootURL, isOpen: { _ in true }
        ) else { return XCTFail("The older version has the library") }
        XCTAssertEqual(instance.pid, 123)
    }

    /// macOS can list a killed app for a moment.
    @MainActor
    func testAKilledCopyThatIsStillListedDoesNotKeepTheLibraryClosed() {
        recordOpenCopy()
        let listing = Listing()
        after(0.3) { listing.includesTheCopy = false }

        guard case .open(.some) = SnipSnapLauncher.openLibrary(at: rootURL, isOpen: { _ in listing.includesTheCopy }) else {
            return XCTFail("The killed copy holds nothing")
        }
    }

    @MainActor
    func testADeadProcessIsNotOpen() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        XCTAssertFalse(SnipSnapLauncher.isOpen(instance(pid: process.processIdentifier)))
    }

    // MARK: Helpers

    @MainActor
    private func answer(at url: URL? = nil, _ show: @escaping @MainActor @Sendable () -> Bool) {
        observers.append(SnipSnapLauncher.answerRequestsToShow(rootPath: (url ?? rootURL).path, show))
    }

    @MainActor
    private func after(_ delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }, forMode: .common)
    }

    private func instance(pid: Int32) -> SnipCLIAppInstance {
        SnipCLIAppInstance(
            pid: pid, launchDate: Date(timeIntervalSince1970: 10),
            applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    }

    @MainActor
    private func recordOpenCopy() {
        let recorded = expectation(description: "The open copy recorded itself")
        let store = SnipCLIRequestStore(rootURL: rootURL)
        let instance = instance(pid: 123)
        Task.detached {
            do { try await store.beginAppSession(instance) } catch { XCTFail("\(error)") }
            recorded.fulfill()
        }
        wait(for: [recorded], timeout: 10)
    }
}
