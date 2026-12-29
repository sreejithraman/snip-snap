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
        var includesTheCopy: Bool
        init(includesTheCopy: Bool) { self.includesTheCopy = includesTheCopy }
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
    func testAnOlderVersionIsNoticedWithoutTheLock() {
        recordOpenCopy()

        guard case .openInOlderVersion(let instance, _) = SnipSnapLauncher.openLibrary(
            at: rootURL, isOpen: { _ in true }
        ) else { return XCTFail("The older version has the library") }
        XCTAssertEqual(instance.pid, 123)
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

    /// The first withdrew its record to quit before the second opened.
    @MainActor
    func testBothOfTwoOlderVersionsMustEndBeforeTheLibraryOpens() throws {
        let first = instance(pid: 123), second = instance(pid: 456)
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        recordOpenCopy(second)
        let secondRecord = try Data(contentsOf: record)
        recordOpenCopy(first)
        let waitingCopy = OpenCopy(rootURL: rootURL)
        let seenCopies = SnipSnapLauncher.SeenCopies()
        after(0.3) { try? secondRecord.write(to: record, options: .atomic) }
        after(0.6) { waitingCopy.lock = nil }

        guard case .openInOlderVersion(second, _) = SnipSnapLauncher.openLibrary(
            at: rootURL, seenCopies: seenCopies, isOpen: { _ in true }
        ) else { return XCTFail("The second one has the library") }
        try FileManager.default.removeItem(at: record)
        guard case .noAnswer = SnipSnapLauncher.openLibrary(
            at: rootURL, seenCopies: seenCopies, launchOrQuitLimit: .milliseconds(300), isOpen: { $0 == first }
        ) else { return XCTFail("The first one can still write") }
        guard case .open(.some) = SnipSnapLauncher.openLibrary(
            at: rootURL, seenCopies: seenCopies, isOpen: { _ in false }
        ) else { return XCTFail("Both ended") }
    }

    @MainActor
    func testAnOlderVersionThatReplacesAnotherIsNoticed() throws {
        let first = instance(pid: 123), second = instance(pid: 456)
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        recordOpenCopy(second)
        let secondRecord = try Data(contentsOf: record)
        recordOpenCopy(first)
        let listing = Listing(includesTheCopy: true)
        after(0.3) {
            listing.includesTheCopy = false
            try? secondRecord.write(to: record, options: .atomic)
        }

        guard case .openInOlderVersion(second, _) = SnipSnapLauncher.openLibrary(
            at: rootURL, launchOrQuitLimit: .milliseconds(300),
            isOpen: { $0 == second || listing.includesTheCopy }
        ) else { return XCTFail("The second one can show its panel") }
    }

    @MainActor
    func testAnOlderVersionIsShownByItsOwnCommand() throws {
        let app = try olderVersion(command: "exit 0")
        recordOpenCopy(app)
        XCTAssertEqual(
            SnipSnapLauncher.showOlderVersion(app, at: rootURL, seenCopies: .init(), isOpen: { _ in true }), .shown)
    }

    @MainActor
    func testAnOlderVersionWhoseCommandIsMissingFailsOrHangsIsReported() throws {
        for command in [nil, "exit 1", "exec sleep 60"] {
            let app = try olderVersion(command: command)
            recordOpenCopy(app)
            XCTAssertEqual(
                SnipSnapLauncher.showOlderVersion(
                    app, at: rootURL, seenCopies: .init(), answerLimit: .milliseconds(300),
                    isOpen: { _ in true }),
                .noAnswer, command ?? "missing")
        }
    }

    /// The first one quits while its command is tried. A second opens and quits before the first ends.
    @MainActor
    func testOlderVersionsThatQuitWhileOneIsAskedMustEndBeforeTheLibraryOpens() throws {
        let first = try olderVersion(command: nil), second = instance(pid: 456)
        let record = rootURL.appendingPathComponent("Agent/Commands/app-instance.json")
        recordOpenCopy(second)
        let secondRecord = try Data(contentsOf: record)
        recordOpenCopy(first)
        let seenCopies = SnipSnapLauncher.SeenCopies()
        after(0.3) { try? secondRecord.write(to: record, options: .atomic) }

        XCTAssertEqual(
            SnipSnapLauncher.showOlderVersion(first, at: rootURL, seenCopies: seenCopies, isOpen: { _ in true }),
            .noLongerRecorded)
        try FileManager.default.removeItem(at: record)
        for remaining in [first, second] {
            guard case .noAnswer = SnipSnapLauncher.openLibrary(
                at: rootURL, seenCopies: seenCopies, launchOrQuitLimit: .milliseconds(300),
                isOpen: { $0 == remaining }
            ) else { return XCTFail("\(remaining.pid) can still write") }
        }
        guard case .open(.some) = SnipSnapLauncher.openLibrary(
            at: rootURL, seenCopies: seenCopies, isOpen: { _ in false }
        ) else { return XCTFail("Both ended") }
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

    /// An app whose bundled command is a script.
    private func olderVersion(command: String?) throws -> SnipCLIAppInstance {
        let app = rootURL.appendingPathComponent("\(UUID().uuidString).app", isDirectory: true)
        let tool = app.appendingPathComponent("Contents/MacOS/snipsnap")
        try FileManager.default.createDirectory(
            at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let command {
            try Data("#!/bin/sh\n\(command)\n".utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        return SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 10), applicationURL: app)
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
