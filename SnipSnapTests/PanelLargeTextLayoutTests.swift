import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
import Synchronization
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    @MainActor
    func testLargePromptTextDoesNotStallSavedSnipCardOrPanelLayout() async throws {
        var uniqueLines: [String] = []
        uniqueLines.reserveCapacity(2_500)
        for index in 0..<2_500 {
            uniqueLines.append(
                "Prompt \(index): write a detailed SwiftUI clipboard manager with lists, search, sync, attachments, and recovery. Include code samples and edge cases."
            )
        }
        let hugePrompt = uniqueLines.joined(separator: "\n")
        XCTAssertGreaterThanOrEqual(hugePrompt.count, 200_000)

        try await assertLargeSnipLayout(hugePrompt)
    }

    @MainActor
    func testLargeMarkdownDoesNotStallSavedSnipCardOrPanelLayout() async throws {
        try await assertLargeSnipLayout(largeMarkdownPrompt())
    }

    @MainActor
    func testMarkdownLargerThanTheWarmCacheKeepsInitialLayoutBounded() async throws {
        let prompt = largeMarkdownPrompt()
        // Both documents have the same collapsed preview.
        let short = prompt.split(separator: "\n", maxSplits: 10).prefix(10).joined(separator: "\n")
        let large = String(repeating: prompt + "\n", count: 4)

        let shortLoading = initialTextLayoutHeight(
            SnipMarkdownContent(source: short) { ItemRowText(content: $0).frame(width: 420) }
        )
        let largeLoading = initialTextLayoutHeight(
            SnipMarkdownContent(source: large) { ItemRowText(content: $0).frame(width: 420) }
        )
        XCTAssertLessThanOrEqual(largeLoading, shortLoading * 2, "Loading card")

        let shortDocument = SnipMarkdownDocuments.shared.acquire(short)
        let largeDocument = SnipMarkdownDocuments.shared.acquire(large)
        await shortDocument.prepare()
        await largeDocument.prepare()
        let previewLines = ItemRowText.previewLineLimit

        // The add command turns large text into an attachment. Seed the saved inline snips.
        let shortPanel = try await snipLayoutPanel(InMemorySnipLibrary(snips: [
            Snip(content: short, origin: .quickEntry, listID: SnipList.inboxID)
        ]))
        let shortPanelHeight = initialTextLayoutHeight(shortPanel, minimumDrawnLines: previewLines)
        let largePanel = try await snipLayoutPanel(InMemorySnipLibrary(snips: [
            Snip(content: large, origin: .quickEntry, listID: SnipList.inboxID)
        ]))
        let largePanelHeight = initialTextLayoutHeight(largePanel, minimumDrawnLines: previewLines)
        XCTAssertLessThanOrEqual(
            largePanelHeight, shortPanelHeight * 2, "Panel"
        )

        let shortPrepared = shortDocument.content
        let largePrepared = largeDocument.content
        XCTAssertFalse(largePrepared.isLoading)
        XCTAssertLessThanOrEqual(
            initialTextLayoutHeight(ItemRowText(content: largePrepared).frame(width: 420)),
            initialTextLayoutHeight(ItemRowText(content: shortPrepared).frame(width: 420)) * 2,
            "Prepared card"
        )
    }

    // SwiftUI measures the hidden expansion probes even when it draws only the preview.
    private final class TextLayoutProbe: TextRenderer, Sendable {
        private let tallest = Mutex<CGFloat>(0)
        private let mostDrawnLines = Mutex<Int>(0)
        var tallestHeight: CGFloat { tallest.withLock { $0 } }
        var drawnLines: Int { mostDrawnLines.withLock { $0 } }

        func sizeThatFits(proposal: ProposedViewSize, text: TextProxy) -> CGSize {
            let size = text.sizeThatFits(proposal)
            tallest.withLock { $0 = max($0, size.height) }
            return size
        }

        func draw(layout: Text.Layout, in context: inout GraphicsContext) {
            mostDrawnLines.withLock { $0 = max($0, layout.count) }
            for line in layout { context.draw(line) }
        }
    }

    @MainActor
    private func initialTextLayoutHeight<Content: View>(
        _ view: Content, minimumDrawnLines: Int = 0
    ) -> CGFloat {
        let probe = TextLayoutProbe()
        _ = firstLayoutTime(view.textRenderer(probe))
        let height = probe.tallestHeight
        XCTAssertGreaterThan(height, 0, "Expected SwiftUI to measure the hosted text")
        XCTAssertGreaterThanOrEqual(probe.drawnLines, minimumDrawnLines, "Expected to draw the snip preview")
        return height
    }

    private func largeMarkdownPrompt() -> String {
        (0..<2_500).map { index in
            "**Prompt \(index):** write a detailed SwiftUI clipboard manager with `Snip` lists, search, sync, attachments, and recovery. Include code samples and edge cases."
        }.joined(separator: "\n")
    }

    @MainActor
    private func assertLargeSnipLayout(_ text: String) async throws {
        let cardTime = firstLayoutTime(
            SnipMarkdownContent(source: text) { content in
                ItemRowText(content: content, isDone: false).frame(width: 420)
            }
        )

        let panel = try await snipLayoutPanel(JSONSnipLibrary(fileURL: storeURL()), adding: text)
        let panelTime = firstLayoutTime(panel)

        let report = "bytes=\(text.utf8.count) card=\(cardTime) panel=\(panelTime)"
        XCTAssertLessThan(cardTime, 0.08, report)
        XCTAssertLessThan(panelTime, 0.25, report)
        let prepared = await SnipMarkdown.prepare(text)
        XCTAssertFalse(prepared.isLoading)
        let preparedCardTime = firstLayoutTime(ItemRowText(content: prepared).frame(width: 420))
        XCTAssertLessThan(preparedCardTime, 0.08, "Prepared card: \(preparedCardTime); \(report)")
        let measurements = XCTAttachment(string: "\(report) prepared-card=\(preparedCardTime)")
        measurements.name = "Large snip layout measurements"
        measurements.lifetime = .keepAlways
        add(measurements)
    }

    @MainActor
    private func snipLayoutPanel(_ library: any SnipLibrary, adding text: String? = nil) async throws -> some View {
        let defaultsName = "SnipSnapLargePromptLayout-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: defaultsName) }
        let model = AppModel(
            library: library,
            defaults: defaults,
            clipboardHistory: ClipboardHistory(
                pasteboard: NSPasteboard(name: .init(defaultsName)),
                defaults: defaults,
                storeURL: try storeURL()
                    .deletingLastPathComponent()
                    .appendingPathComponent("clipboard.json")
            )
        )
        if let text {
            let added = await model.add(content: text, origin: .quickEntry)
            XCTAssertTrue(added)
        } else {
            await model.waitForInitialLoad()
        }
        return ContentView(
            coordinator: AppCoordinator(
                model: model,
                shortcutSettings: ShortcutSettings(defaults: defaults),
                isAccessibilityTrusted: { true },
                accessibilitySetupDefaults: isolatedDefaults()
            ),
            fileDropController: PanelFileDropController(),
            dragSessionController: PanelDragSessionController()
        )
        .environmentObject(model)
        .environmentObject(ShortcutSettings(defaults: defaults))
        .frame(width: 620, height: 720)
    }

    @MainActor
    private func firstLayoutTime<Content: View>(_ view: Content) -> TimeInterval {
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: 620, height: 720)
        let window = NSWindow(
            contentRect: hostingView.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        let start = CFAbsoluteTimeGetCurrent()
        window.orderFrontRegardless()
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        if let bitmap = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) {
            hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        window.orderOut(nil)
        processLifetimePanelSearchWindows.append(window)
        return elapsed
    }
}
