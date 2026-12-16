import XCTest
import SnipSnapCore
import AppKit
import Combine
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    func testPanelPastedImageStagingWritesAnImageFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapPasteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data([7, 8, 9])

        let result = PanelPastedImageStaging.write(
            [.data(fileName: "Screenshot.png", data: data)],
            to: directory
        )
        let urls = try result.get()
        let url = try XCTUnwrap(urls.first)

        XCTAssertEqual(url.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    @MainActor
    func testClipboardRestoredFilePreviewKeepsMountedTextExpanded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let filesRoot = root.appendingPathComponent("ClipboardFiles", isDirectory: true)
        try FileManager.default.createDirectory(at: filesRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = filesRoot.appendingPathComponent("restored.png")
        let entry = ClipboardEntry(
            items: [.init(representations: [.init(type: "public.file-url", data: Data(file.absoluteString.utf8))])],
            plainText: (1...10).map { "Line \($0): keep this expanded during file restoration." }.joined(separator: "\n"),
            ownedFiles: [.init(name: "restored.png", relativePath: "restored.png")]
        )
        let history = ClipboardHistory(
            pasteboard: NSPasteboard(name: .init("preview-\(UUID().uuidString)")),
            storeURL: root.appendingPathComponent("clipboard.json")
        )
        let resolved = history.resolvedEntry(entry)
        XCTAssertEqual(resolved.fileURLs, [file], "Owned URLs resolve even while their bytes are absent")
        let probe = ClipboardPreviewRefreshProbe(entry: resolved)
        let host = NSHostingView(rootView: ClipboardPreviewRefreshTestView(probe: probe))
        host.frame = CGRect(x: 0, y: 0, width: 560, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        processLifetimePanelSearchWindows.append(window)
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        let collapsedHeight = probe.rowFrame.height
        let textY = probe.rowFrame.minY + 24
        let textPoint = host.convert(
            CGPoint(x: probe.rowFrame.minX + 80, y: host.isFlipped ? textY : host.bounds.height - textY),
            to: nil
        )
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: textPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
            await Task.yield()
        }
        let expanded = await layOut(host) { probe.rowFrame.height > collapsedHeight + 50 }
        XCTAssertTrue(expanded, "Clicking the text expands all ten lines")
        let expandedHeight = probe.rowFrame.height
        XCTAssertFalse(try clipboardPreviewHasRedPixels(host))

        let image = NSImage(size: CGSize(width: 512, height: 512))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
        probe.revision += 1
        for _ in 0..<60 {
            if try clipboardPreviewHasRedPixels(host) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(try clipboardPreviewHasRedPixels(host), "The visible file tile should recover at the same URL")
        XCTAssertEqual(probe.rowFrame.height, expandedHeight, accuracy: 1, "Preview refresh must keep all ten lines visible")
        XCTAssertEqual(probe.entry, history.resolvedEntry(entry))
        XCTAssertEqual(probe.entry, resolved)
    }

    @MainActor
    func testColdDragPreviewLookupDoesNotDecodeTheFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapDragPreviewTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("preview.png")
        try Data(repeating: 7, count: 1_024).write(to: file)

        XCTAssertNil(PreviewImageCache.shared.cachedFileThumbnail(url: file, scale: 2))
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(PreviewImageCache.shared.cachedFileThumbnail(url: file, scale: 2))
    }

    @MainActor
    func testClipboardPreviewDownsamplesToTheRequestedPixelSize() async throws {
        let source = NSImage(size: CGSize(width: 1_000, height: 1_000))
        source.lockFocus()
        NSColor.systemRed.setFill()
        NSRect(origin: .zero, size: source.size).fill()
        source.unlockFocus()
        let tiffData = try XCTUnwrap(source.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiffData))
        let pngData = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))

        let preview = await PreviewImageCache.shared.clipboardImage(
            id: UUID(),
            data: pngData,
            size: CGSize(width: 42, height: 42),
            scale: 2
        )
        let largestPixelSide = try XCTUnwrap(preview).representations
            .map { max($0.pixelsWide, $0.pixelsHigh) }
            .max() ?? 0

        XCTAssertLessThanOrEqual(largestPixelSide, 84)
    }

    @MainActor
    func testMarkdownPreviewTruncatesRenderedTextAndKeepsItsEmphasis() async {
        let source = "**" + String(repeating: "🧑🏽‍💻", count: 850) + "**"
        let content = await SnipMarkdown.prepare(source)
        let presentation = content.presentation(lineLimit: 5)

        XCTAssertTrue(presentation.isTruncated)
        XCTAssertEqual(String(presentation.preview.characters), String(repeating: "🧑🏽‍💻", count: 800) + "…")
        XCTAssertEqual(String(presentation.fullText.characters), String(repeating: "🧑🏽‍💻", count: 850))
        XCTAssertTrue(presentation.preview.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    }

    @MainActor
    func testClipboardTextPresentationKeepsLiteralMarkdown() {
        let presentation = SnipTextContent.literal("# Heading\n**literal**").presentation(lineLimit: 5)

        XCTAssertFalse(presentation.isTruncated)
        XCTAssertEqual(String(presentation.preview.characters), "# Heading\n**literal**")
    }
}

@MainActor private final class ClipboardPreviewRefreshProbe: ObservableObject {
    let entry: ClipboardEntry
    @Published var revision = 0
    @Published var rowFrame = CGRect.zero
    init(entry: ClipboardEntry) { self.entry = entry }
}

private struct ClipboardPreviewRefreshTestView: View {
    @ObservedObject var probe: ClipboardPreviewRefreshProbe
    private let controller = PanelDragSessionController()
    private let interaction = PanelCardInteractionController()
    private let useSource = PanelUseSource(
        use: PanelUseState(defaults: UserDefaults(suiteName: "SnipSnapTests-preview-\(UUID())")!),
        destination: ClipboardDestination(), canPaste: false
    )
    var body: some View {
        ClipboardEntryRow(
            entry: probe.entry, dragSessionController: controller,
            commandNumber: nil, onPickCommandNumber: {}, copiedPulse: nil,
            onPreviewAttachments: { _, _ in }, filePreviewRevision: probe.revision,
            useSource: useSource, interaction: interaction, contextMenu: nil,
            onSelect: { true }, onOpen: {}, onUse: { _ in }, onDraggedOut: {}, perform: { _ in }
        )
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.rowFrame = $0 }
        .padding(20)
    }
}

@MainActor private func clipboardPreviewHasRedPixels(_ host: NSView) throws -> Bool {
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    let captured = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: captured)
    // Normalize the display profile before sampling the fixture's RGB colors.
    let bitmap = try XCTUnwrap(captured.converting(to: .sRGB, renderingIntent: .default))
    var count = 0
    for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
            if let color = bitmap.colorAt(x: x, y: y),
               color.redComponent > 0.8, color.greenComponent < 0.2, color.blueComponent < 0.2 {
                count += 1
            }
        }
    }
    return count > 50
}
