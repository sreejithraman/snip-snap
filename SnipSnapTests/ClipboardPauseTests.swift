import AppKit
import SnipSnapCore
import XCTest
@testable import SnipSnap

extension ClipboardHistoryTests {
    func testPauseAndScopedSuppressionSkipChanges() throws {
        let context = try makeContext()
        writeText("Initial", to: context.pasteboard)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["Initial"])

        context.history.setPaused(true)
        writeText("While paused", to: context.pasteboard)
        context.history.poll()
        context.history.setPaused(false)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["Initial"])

        let token = context.history.beginSuppression()
        writeText("Temporary copy", to: context.pasteboard)
        context.history.poll()
        context.history.endSuppression(token)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["Initial"])

        writeText("User copy", to: context.pasteboard)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["User copy", "Initial"])
    }

    func testPausingDuringGeneralBoardConversionAdmitsNothing() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(capture: (generalPasteboard: true, conversion: gate.convert))
        writeText("Copied before pause", to: context.pasteboard)

        context.history.poll()
        try await waitUntil { gate.isHolding }
        context.history.setPaused(true)
        gate.release()
        await context.history.flushPersistence()

        context.history.setPaused(false)
        writeText("Copied after resume", to: context.pasteboard)
        context.history.poll()
        await context.history.waitForPendingCapture()
        XCTAssertEqual(context.history.entries.map(\.text), ["Copied after resume"])
    }

    func testSuppressingDuringGeneralBoardConversionAdmitsNothing() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(capture: (generalPasteboard: true, conversion: gate.convert))
        writeText("Copied before suppression", to: context.pasteboard)

        context.history.poll()
        try await waitUntil { gate.isHolding }
        let token = context.history.beginSuppression()
        gate.release()
        await context.history.flushPersistence()

        context.history.endSuppression(token)
        writeText("Copied after suppression", to: context.pasteboard)
        context.history.poll()
        await context.history.waitForPendingCapture()
        XCTAssertEqual(context.history.entries.map(\.text), ["Copied after suppression"])
    }

    func testPausingOrSuppressingBeforeTheGeneralBoardReadAdmitsNothing() async throws {
        let context = try makeContext(capture: (generalPasteboard: true, conversion: { build in build() }))
        writeText("Copied before pause", to: context.pasteboard)
        context.history.poll()
        context.history.setPaused(true)
        await context.history.flushPersistence()
        context.history.setPaused(false)

        writeText("Copied before suppression", to: context.pasteboard)
        context.history.poll()
        let token = context.history.beginSuppression()
        await context.history.flushPersistence()
        context.history.endSuppression(token)

        XCTAssertTrue(context.history.entries.isEmpty)
    }

    func testClearingBeforeTheGeneralBoardReadKeepsTheCopyForTheNextPoll() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(
            persistedEntries: [clipboardEntry("Earlier")],
            capture: (generalPasteboard: true, conversion: gate.convert)
        )
        await context.history.flushPersistence()
        writeText("Copied during clear", to: context.pasteboard)

        context.history.poll()
        context.history.clear()
        context.history.poll()
        try await waitUntil { gate.isHolding && context.history.entries.isEmpty }
        gate.release()
        await context.history.flushPersistence()

        XCTAssertEqual(context.history.entries.map(\.text), ["Copied during clear"])
    }

    func testPausingDuringLargeCaptureConversionAdmitsNothing() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(capture: (generalPasteboard: false, conversion: gate.convert))
        let item = NSPasteboardItem()
        item.setString("Large private image", forType: .string)
        item.setData(
            Data(repeating: 7, count: ClipboardHistory.backgroundProcessingThreshold),
            forType: .png
        )
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([item]))

        context.history.poll()
        try await waitUntil { gate.isHolding }
        context.history.setPaused(true)
        gate.release()
        await context.history.flushPersistence()

        XCTAssertTrue(context.history.entries.isEmpty)
    }

    func testPauseSurvivesRelaunch() throws {
        let context = try makeContext()
        context.history.setPaused(true)

        let reopened = ClipboardHistory(
            pasteboard: context.pasteboard,
            defaults: context.defaults,
            storeURL: context.storeURL
        )

        XCTAssertTrue(reopened.isPaused)
        writeText("Ignored after relaunch", to: context.pasteboard)
        reopened.poll()
        XCTAssertTrue(reopened.entries.isEmpty)
    }
}

private final class ClipboardConversionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var holdsNextConversion = true
    private var heldConversion: CheckedContinuation<Void, Never>?

    var isHolding: Bool {
        lock.withLock { heldConversion != nil }
    }

    func convert(_ build: @escaping @Sendable () -> ClipboardEntry) async -> ClipboardEntry {
        await withCheckedContinuation { continuation in
            let holds = lock.withLock {
                guard holdsNextConversion else { return false }
                holdsNextConversion = false
                heldConversion = continuation
                return true
            }
            if !holds { continuation.resume() }
        }
        return build()
    }

    func release() {
        let continuation = lock.withLock {
            defer { heldConversion = nil }
            return heldConversion
        }
        continuation?.resume()
    }
}
