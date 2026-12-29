import AppKit
import XCTest
@testable import SnipSnap

final class SnipSnapLauncherTests: XCTestCase {
    private let rootPath = "/tmp/SnipSnapLauncherTests-\(UUID().uuidString)"

    @MainActor
    func testTheOpenCopyShowsItselfAndAnswers() {
        var shown = 0
        let observer = SnipSnapLauncher.answerRequestsToShow(rootPath: rootPath) { shown += 1; return true }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        let answer = SnipSnapLauncher.askToShow(rootPath: rootPath, waitingAtMost: .seconds(10), isOpen: { true })

        XCTAssertEqual(answer, .shown)
        XCTAssertEqual(shown, 1)
    }

    @MainActor
    func testACopyThatShowsAnotherLibraryDoesNotAnswer() {
        let observer = SnipSnapLauncher.answerRequestsToShow(rootPath: rootPath + "-other") { true }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        let answer = SnipSnapLauncher.askToShow(rootPath: rootPath, waitingAtMost: .milliseconds(300), isOpen: { true })

        XCTAssertEqual(answer, .silence)
    }

    /// The new copy then opens the library itself.
    @MainActor
    func testACopyThatIsQuittingDoesNotAnswerAndIsSeenToClose() {
        var wasAsked = false
        let observer = SnipSnapLauncher.answerRequestsToShow(rootPath: rootPath) { wasAsked = true; return false }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        let answer = SnipSnapLauncher.askToShow(
            rootPath: rootPath, waitingAtMost: .seconds(10), isOpen: { !wasAsked })

        XCTAssertEqual(answer, .closed)
    }
}
