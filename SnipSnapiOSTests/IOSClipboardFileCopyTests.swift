import Observation
import ImageIO
import os
import SnipSnapCore
import SnipSnapCloud
import SnipSnapPersistence
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS

@MainActor
final class IOSClipboardFileCopyTests: XCTestCase {
    func testFileCopyReadsOffMainThreadAndPreservesMixedRepresentations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("original.bin")
        let original = Data([0, 1, 2, 250, 255])
        try original.write(to: url)
        let read = ClipboardCopyReadGate()
        let preferencesName = UUID().uuidString
        let preferences = UserDefaults(suiteName: preferencesName)!
        defer { preferences.removePersistentDomain(forName: preferencesName) }
        let clipboard = IOSClipboardModel(rootURL: root,
            settings: SyncedContentSettingsModel(mode: .localOnly), preferences: preferences,
            readCopyFile: { try read.read($0) })
        let html = Data("<b>Original text</b>".utf8)
        let entry = ClipboardEntry(items: [
            .init(representations: [
                .init(type: UTType.utf8PlainText.identifier, data: Data("Original text".utf8)),
                .init(type: UTType.html.identifier, data: html),
            ]),
            .init(representations: [.init(type: UTType.fileURL.identifier, data: Data(url.absoluteString.utf8))]),
        ])
        let feedbackModel = IOSAppModel(library: ModelTestLibrary())
        let coordinator = IOSCopyShareCoordinator()
        let text = ClipboardEntry(items: [.init(representations: [
            .init(type: UTType.utf8PlainText.identifier, data: Data("Earlier copy".utf8)),
        ])])
        let earlierSucceeded = await coordinator.copyClipboardEntry(text, clipboard: clipboard, model: feedbackModel).value
        XCTAssertTrue(earlierSucceeded)
        let earlierFeedback = try XCTUnwrap(feedbackModel.toast)
        XCTAssertEqual(earlierFeedback.message, "Snapped")
        UIPasteboard.general.string = "Previous pasteboard"
        let copying = coordinator.copyClipboardEntry(entry, clipboard: clipboard, model: feedbackModel)
        defer {
            copying.cancel()
            read.resume.signal()
        }
        await fulfillment(of: [read.entered], timeout: TestReadiness.timeout)
        let pendingText = try await ClipboardTestPasteboard.read { $0.string }
        XCTAssertEqual(pendingText, "Previous pasteboard")
        XCTAssertEqual(feedbackModel.toast?.id, earlierFeedback.id, "Pending work must not publish success feedback")
        XCTAssertFalse(read.wasMainThread)
        read.resume.signal()
        let succeeded = await copying.value
        XCTAssertTrue(succeeded)
        XCTAssertNotEqual(feedbackModel.toast?.id, earlierFeedback.id)
        XCTAssertEqual(feedbackModel.toast?.detail, "Copied to clipboard")
        let copiedText = try await ClipboardTestPasteboard.read { $0.string }
        let copiedHTML = try await ClipboardTestPasteboard.read { $0.data(forPasteboardType: UTType.html.identifier) }
        XCTAssertEqual(copiedText, "Original text")
        XCTAssertEqual(copiedHTML, html)
        let type = UTType(filenameExtension: "bin")?.identifier ?? UTType.data.identifier
        let copiedFiles = try await ClipboardTestPasteboard.read {
            $0.data(forPasteboardType: type, inItemSet: IndexSet(integer: 1))
        }
        XCTAssertEqual(copiedFiles, [original])
        UIPasteboard.general.items = []
    }

    func testNewerSnipCopyPreventsLateClipboardPublication() async throws {
        for fails in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("older.bin")
            try Data([42]).write(to: url)
            let read = ClipboardCopyReadGate(fails: fails)
            let preferencesName = UUID().uuidString
            let preferences = UserDefaults(suiteName: preferencesName)!
            defer { preferences.removePersistentDomain(forName: preferencesName) }
            let clipboard = IOSClipboardModel(rootURL: root,
                settings: SyncedContentSettingsModel(mode: .localOnly), preferences: preferences,
                readCopyFile: { try read.read($0) })
            let entry = ClipboardEntry(items: [.init(representations: [
                .init(type: UTType.fileURL.identifier, data: Data(url.absoluteString.utf8)),
            ])])
            UIPasteboard.general.string = "Previous pasteboard"
            let pasteboard = RecordingPasteboard()
            let coordinator = IOSCopyShareCoordinator(pasteboard: pasteboard)
            let snip = Snip(content: "Newer copy", origin: .quickEntry)
            let model = IOSAppModel(library: ModelTestLibrary(snips: [snip]))
            await model.load()
            let older = coordinator.copyClipboardEntry(entry, clipboard: clipboard, model: model)
            await fulfillment(of: [read.entered], timeout: TestReadiness.timeout)
            let newer = await coordinator.copyText(snips: [snip], model: model)
            let latestFeedback = try XCTUnwrap(model.toast)
            read.resume.signal()
            let olderSucceeded = await older.value
            XCTAssertTrue(newer)
            XCTAssertFalse(olderSucceeded)
            XCTAssertEqual(pasteboard.writes, [[.text("Newer copy")]])
            let unchangedText = try await ClipboardTestPasteboard.read { $0.string }
            XCTAssertEqual(unchangedText, "Previous pasteboard")
            UIPasteboard.general.items = []
            XCTAssertNil(clipboard.errorMessage)
            XCTAssertEqual(model.toast?.id, latestFeedback.id)
            XCTAssertEqual(model.toast?.action, .undoDone)
            XCTAssertEqual(model.toast?.detail, "Text copied · Marked Done")
        }
    }

    func testUnreadableFilePreservesPasteboardAndCanRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("retry.bin")
        let preferencesName = UUID().uuidString
        let preferences = UserDefaults(suiteName: preferencesName)!
        defer { preferences.removePersistentDomain(forName: preferencesName) }
        let clipboard = IOSClipboardModel(rootURL: root,
            settings: SyncedContentSettingsModel(mode: .localOnly), preferences: preferences)
        let entry = ClipboardEntry(items: [.init(representations: [
            .init(type: UTType.fileURL.identifier, data: Data(url.absoluteString.utf8)),
        ])])
        UIPasteboard.general.string = "Keep on failure"
        let feedbackModel = IOSAppModel(library: ModelTestLibrary())
        let coordinator = IOSCopyShareCoordinator()
        let failed = await coordinator.copyClipboardEntry(entry, clipboard: clipboard, model: feedbackModel).value
        XCTAssertFalse(failed)
        let unchangedText = try await ClipboardTestPasteboard.read { $0.string }
        XCTAssertEqual(unchangedText, "Keep on failure")
        XCTAssertNotNil(clipboard.errorMessage)
        XCTAssertNil(feedbackModel.toast)
        let bytes = Data([7, 8, 9])
        try bytes.write(to: url)
        let retried = await coordinator.copyClipboardEntry(entry, clipboard: clipboard, model: feedbackModel).value
        XCTAssertTrue(retried)
        XCTAssertEqual(feedbackModel.toast?.message, "Snapped")
        XCTAssertEqual(feedbackModel.toast?.detail, "Copied to clipboard")
        XCTAssertNil(clipboard.errorMessage, "A successful retry must clear the earlier copy error")
        let type = UTType(filenameExtension: "bin")?.identifier ?? UTType.data.identifier
        let copiedBytes = try await ClipboardTestPasteboard.read { $0.data(forPasteboardType: type) }
        XCTAssertEqual(copiedBytes, bytes)
        UIPasteboard.general.items = []
    }
}

enum ClipboardTestPasteboard {
    private struct ReadUnavailable: LocalizedError {
        var errorDescription: String? {
            "Timed out reading the test pasteboard fixture. Check Paste from Other Apps permission for the isolated Snip Snap test host."
        }
    }

    /// Only read payloads the test host has written. UIKit can still block a synchronous
    /// read behind a system paste alert, so keep the read off the XCTest main actor.
    static func read<Value: Sendable>(
        _ load: @escaping @Sendable (UIPasteboard) -> Value?
    ) async throws -> Value? {
        let result = OSAllocatedUnfairLock(initialState: Optional<Value>.none)
        let finished = XCTestExpectation(description: "Read test pasteboard fixture")
        DispatchQueue.global(qos: .userInitiated).async {
            let value = load(.general)
            result.withLock { $0 = value }
            finished.fulfill()
        }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            throw ReadUnavailable()
        }
        return result.withLock { $0 }
    }
}

private final class ClipboardCopyReadGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "Clipboard file read started")
    let resume = DispatchSemaphore(value: 0)
    private let fails: Bool
    init(fails: Bool = false) { self.fails = fails }
    private let lock = NSLock()
    private var storedWasMainThread = true
    var wasMainThread: Bool { lock.withLock { storedWasMainThread } }
    func read(_ url: URL) throws -> Data {
        lock.withLock { storedWasMainThread = Thread.isMainThread }
        entered.fulfill()
        guard resume.wait(timeout: .now() + TestReadiness.timeout) == .success else { throw CocoaError(.fileReadUnknown) }
        if fails { throw CocoaError(.fileReadUnknown) }
        return try Data(contentsOf: url)
    }
}
