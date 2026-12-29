import AppKit
import os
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
        var includesTheCopy: Bool
        init(includesTheCopy: Bool) { self.includesTheCopy = includesTheCopy }
    }

    /// Tries to take the library from another thread, so that even a brief release of the lock is noticed.
    private final class Contender: Sendable {
        private let rootURL: URL
        private let state = OSAllocatedUnfairLock(initialState: (isStopped: false, tookLibrary: false))

        init(rootURL: URL) { self.rootURL = rootURL }

        func start() {
            Thread.detachNewThread { [self] in
                while !state.withLock({ $0.isStopped || $0.tookLibrary }) {
                    if case .locked = OpenLibraryLock.attempt(rootURL: rootURL) {
                        state.withLock { if !$0.isStopped { $0.tookLibrary = true } }
                    }
                }
            }
        }

        /// Whether it ever took the library.
        func stop() -> Bool {
            state.withLock {
                $0.isStopped = true
                return $0.tookLibrary
            }
        }
    }

    @MainActor
    override func tearDown() async throws {
        observers.forEach(DistributedNotificationCenter.default().removeObserver)
        observers = []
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

    /// Its record appears after the time that a copy recorded from the start would have had.
    @MainActor
    func testACopyThatTookLongToStartGetsTheWholeTimeToAnswer() {
        let copy = OpenCopy(rootURL: rootURL)
        recordOpenCopy()
        let listing = Listing(includesTheCopy: false)
        after(0.6) {
            listing.includesTheCopy = true
            self.answer { copy.requests += 1; return true }
        }

        guard case .shownByOpenCopy = SnipSnapLauncher.openLibrary(
            at: rootURL, answerLimit: .milliseconds(500), isOpen: { _ in listing.includesTheCopy }
        ) else { return XCTFail("The open copy answered") }
        XCTAssertEqual(copy.requests, 1)
    }

    @MainActor
    func testACopyThatAnswersAndThenStartsToQuitLeavesTheLibraryOpen() {
        let copy = OpenCopy(rootURL: rootURL)
        recordOpenCopy()
        let listing = Listing(includesTheCopy: true)
        answer { listing.includesTheCopy = false; return true }
        after(1) { copy.lock = nil }

        guard case .open(.some) = SnipSnapLauncher.openLibrary(
            at: rootURL, isOpen: { _ in listing.includesTheCopy }
        ) else { return XCTFail("The old copy quit") }
    }

    @MainActor
    func testARepeatedRequestDoesNotShowThePanelAgain() {
        let copy = OpenCopy(rootURL: rootURL)
        answer { copy.requests += 1; return true }
        for request in ["one", "two", "one"] {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("world.sree.snipsnap.show-open-copy"), object: rootURL.path,
                userInfo: ["request": request], deliverImmediately: true)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))

        XCTAssertEqual(copy.requests, 2)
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
    func testAnOlderVersionIsShownByItsOwnCommand() throws {
        recordOpenCopy(try olderVersion(command: "exit 0"))

        guard case .shownByOpenCopy = SnipSnapLauncher.openLibrary(at: rootURL, isOpen: { _ in true }) else {
            return XCTFail("The older version has the library")
        }
    }

    @MainActor
    func testAnOlderVersionWhoseCommandIsMissingFailsOrHangsIsReported() throws {
        for command in [nil, "exit 1", "exec sleep 60"] {
            recordOpenCopy(try olderVersion(command: command))

            guard case .noAnswer = SnipSnapLauncher.openLibrary(
                at: rootURL, answerLimit: .milliseconds(300), isOpen: { _ in true }
            ) else { return XCTFail(command ?? "missing") }
        }
    }

    /// macOS can list a killed app for a moment.
    @MainActor
    func testAKilledCopyThatIsStillListedDoesNotKeepTheLibraryClosed() {
        recordOpenCopy()
        let listing = Listing(includesTheCopy: true)
        after(0.3) { listing.includesTheCopy = false }

        guard case .open(.some) = SnipSnapLauncher.openLibrary(
            at: rootURL, isOpen: { _ in listing.includesTheCopy }
        ) else { return XCTFail("The killed copy holds nothing") }
    }

    /// It withdraws its record first, and still writes until it ends.
    @MainActor
    func testAnOlderVersionThatIsQuittingIsWaitedFor() throws {
        recordOpenCopy()
        let listing = Listing(includesTheCopy: true)
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        after(0.3) { try? FileManager.default.removeItem(at: record) }
        after(1.5) { listing.includesTheCopy = false }

        guard case .open(.some) = SnipSnapLauncher.openLibrary(
            at: rootURL, isOpen: { _ in listing.includesTheCopy }
        ) else { return XCTFail("The older version quit") }
        XCTAssertFalse(listing.includesTheCopy)
    }

    @MainActor
    func testAnOlderVersionThatIsStuckQuittingIsReported() throws {
        recordOpenCopy()
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        after(0.3) { try? FileManager.default.removeItem(at: record) }

        guard case .noAnswer = SnipSnapLauncher.openLibrary(
            at: rootURL, launchOrQuitLimit: .milliseconds(300), isOpen: { _ in true }
        ) else { return XCTFail("The older version can still write") }
    }

    /// Another waiting copy held the lock, and was killed after the older version withdrew its record.
    @MainActor
    func testAnOlderVersionSeenBeforeTheLockWasFreeIsWaitedFor() throws {
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        for quits in [false, true] {
            let waitingCopy = OpenCopy(rootURL: rootURL)
            recordOpenCopy()
            let listing = Listing(includesTheCopy: true)
            after(0.3) { try? FileManager.default.removeItem(at: record) }
            after(0.6) { waitingCopy.lock = nil }
            if quits { after(1.5) { listing.includesTheCopy = false } }

            let outcome = SnipSnapLauncher.openLibrary(
                at: rootURL, launchOrQuitLimit: quits ? .seconds(30) : .seconds(1),
                isOpen: { _ in listing.includesTheCopy })

            switch outcome {
            case .open(.some) where quits: XCTAssertFalse(listing.includesTheCopy)
            case .noAnswer where !quits: break
            default: XCTFail("\(outcome)")
            }
        }
    }

    /// While the first one's command runs, a second one opens and starts to quit. Either can be the last to end.
    /// Another new copy, which saw neither, tries to take the library all the while.
    @MainActor
    func testTheLibraryStaysClosedUntilEveryOlderVersionEnds() throws {
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        let second = instance(pid: 456)
        recordOpenCopy(second)
        let secondRecord = try Data(contentsOf: record)
        for firstEndsLast in [false, true] {
            let started = rootURL.appendingPathComponent("started-\(firstEndsLast)")
            let first = try olderVersion(command: "touch '\(started.path)'; exec sleep 60")
            recordOpenCopy(first)
            let firstListing = Listing(includesTheCopy: true), secondListing = Listing(includesTheCopy: true)
            let (endsFirst, endsLast) = firstEndsLast ? (secondListing, firstListing) : (firstListing, secondListing)
            let contender = Contender(rootURL: rootURL)
            after(0.3) { contender.start() }
            onceExists(started) {
                self.after(0.2) { try? secondRecord.write(to: record, options: .atomic) }
                self.after(0.6) { try? FileManager.default.removeItem(at: record) }
                self.after(1) { endsFirst.includesTheCopy = false }
                // After the command's time is up.
                self.after(3) { endsLast.includesTheCopy = false }
            }

            guard case .open(let lock?) = SnipSnapLauncher.openLibrary(
                at: rootURL, answerLimit: .seconds(2),
                isOpen: { ($0 == first ? firstListing : secondListing).includesTheCopy }
            ) else { return XCTFail("Both ended") }

            XCTAssertFalse(endsLast.includesTheCopy)
            XCTAssertFalse(contender.stop(), "Another copy took the library first")
            withExtendedLifetime(lock) {}
        }
    }

    @MainActor
    func testAnOlderVersionThatReplacesAnotherIsShown() throws {
        let first = instance(pid: 123), second = try olderVersion(command: "exit 0", pid: 456)
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        recordOpenCopy(second)
        let secondRecord = try Data(contentsOf: record)
        recordOpenCopy(first)
        let listing = Listing(includesTheCopy: true)
        after(0.3) {
            listing.includesTheCopy = false
            try? secondRecord.write(to: record, options: .atomic)
        }

        guard case .shownByOpenCopy = SnipSnapLauncher.openLibrary(
            at: rootURL, launchOrQuitLimit: .milliseconds(300),
            isOpen: { $0 == second || listing.includesTheCopy }
        ) else { return XCTFail("The second one can show its panel") }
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

    @MainActor
    private func onceExists(_ url: URL, _ action: @escaping @MainActor @Sendable () -> Void) {
        after(0.05) {
            if FileManager.default.fileExists(atPath: url.path) { action() } else { self.onceExists(url, action) }
        }
    }

    /// An app whose bundled command is a script.
    private func olderVersion(command: String?, pid: Int32 = 123) throws -> SnipCLIAppInstance {
        let app = rootURL.appendingPathComponent("\(UUID().uuidString).app", isDirectory: true)
        let tool = app.appendingPathComponent("Contents/MacOS/snipsnap")
        try FileManager.default.createDirectory(
            at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let command {
            try Data("#!/bin/sh\n\(command)\n".utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        return SnipCLIAppInstance(pid: pid, launchDate: Date(timeIntervalSince1970: 10), applicationURL: app)
    }

    private func instance(pid: Int32) -> SnipCLIAppInstance {
        SnipCLIAppInstance(
            pid: pid, launchDate: Date(timeIntervalSince1970: 10),
            applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    }

    @MainActor
    private func recordOpenCopy(_ copy: SnipCLIAppInstance? = nil) {
        let recorded = expectation(description: "The open copy recorded itself")
        let store = SnipCLIRequestStore(rootURL: rootURL)
        let instance = copy ?? instance(pid: 123)
        Task.detached {
            do { try await store.beginAppSession(instance) } catch { XCTFail("\(error)") }
            recorded.fulfill()
        }
        wait(for: [recorded], timeout: 10)
    }
}
