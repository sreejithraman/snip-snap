import Observation
import ImageIO
import SnipSnapCore
import SnipSnapCloud
import SnipSnapPersistence
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS

@MainActor
final class ClipboardRowPreviewTests: XCTestCase {
    func testLongPreviewKeepsASelectableReadOnlyDocumentThroughTheLastLine() async throws {
        let text = String(repeating: "Line with emoji 🧑🏽‍💻\r\n", count: 3_000) + "最後"
        let entry = ClipboardEntry(items: [], plainText: text)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let content = ClipboardPreviewContent(entry: entry, fileStore: ClipboardFileStore(rootURL: root), fileRevision: 0)
        let window = try mountTransitionWindow(content)
        defer { window.isHidden = true }
        window.traitOverrides.preferredContentSizeCategory = .large
        func document(in view: UIView) -> UITextView? {
            if let text = view as? UITextView { return text }
            for child in view.subviews {
                if let text = document(in: child) { return text }
            }
            return nil
        }
        let ready = await TestReadiness.wait { document(in: window)?.text == text }
        XCTAssertTrue(ready)
        let view = try XCTUnwrap(document(in: window))
        XCTAssertFalse(view.isEditable)
        XCTAssertTrue(view.isSelectable)
        let initialSize = try XCTUnwrap(view.font?.pointSize)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraLarge
        let scaled = await TestReadiness.wait { (view.font?.pointSize ?? 0) > initialSize }
        XCTAssertTrue(scaled)
        view.selectedRange = NSRange(text.startIndex..., in: text)
        XCTAssertEqual(view.selectedRange.length, text.utf16.count)
        view.scrollRangeToVisible((text as NSString).range(of: "最後"))
        let scrolled = await TestReadiness.wait { view.contentOffset.y > 0 }
        XCTAssertTrue(scrolled)
        XCTAssertEqual(view.text, text)
    }

    func testInlineImageRowReusesThumbnailsAfterRefreshAndCopiesOriginalBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let originals = try [(1024, 512), (512, 1024), (1024, 1024)].map {
            try XCTUnwrap(UIImage(cgImage: thumbnailTestImage(width: $0.0, height: $0.1)).pngData())
        }
        let entry = ClipboardEntry(items: originals.map {
            .init(representations: [.init(type: UTType.png.identifier, data: $0)])
        }, plainText: "Three original clipboard images")
        let store = ClipboardHistoryStore(url: root.appendingPathComponent("clipboard.json"))
        _ = try await store.insert(entry)
        let preferencesName = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: preferencesName))
        defer { preferences.removePersistentDomain(forName: preferencesName) }
        let model = IOSClipboardModel(rootURL: root, settings: SyncedContentSettingsModel(mode: .localOnly), preferences: preferences)
        await model.load()
        let host = UIHostingController(rootView: ClipboardItemRow(entry: entry, model: model, onCopy: {}))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        let size = CGSize(width: 64, height: 64)
        let scale = host.traitCollection.displayScale
        let keys = (0..<3).map { ClipboardImageThumbnailID(entry: entry, representationIndex: $0) }
        func cached() -> [CGImage] {
            keys.compactMap { AttachmentThumbnailCache.shared.cachedClipboardImage(id: $0, size: size, scale: scale) }
        }
        _ = await TestReadiness.wait { cached().count == 3 }
        let before = cached()
        XCTAssertEqual(before.count, 3)
        let revision = model.filePreviewRevision
        await model.load()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThan(model.filePreviewRevision, revision)
        XCTAssertEqual(cached().count, 3)
        XCTAssertTrue(zip(before, cached()).allSatisfy { $0 === $1 })
        XCTAssertTrue(cached().allSatisfy { max($0.width, $0.height) <= Int(64 * scale) })
        guard await model.copy(entry) else {
            XCTFail("The preview fixture could not publish its original images.")
            return
        }
        let copiedImages = try await ClipboardTestPasteboard.read {
            $0.data(forPasteboardType: UTType.png.identifier, inItemSet: IndexSet(integersIn: 0..<3))
        }
        XCTAssertEqual(copiedImages, originals)
        UIPasteboard.general.items = []
        XCTAssertEqual(model.entries.first?.items, entry.items)
    }

    func testMountedRowReloadsRestoredFileAtTheSameURL() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let filesRoot = root.appendingPathComponent("ClipboardFiles", isDirectory: true)
        try FileManager.default.createDirectory(at: filesRoot, withIntermediateDirectories: true)
        let url = filesRoot.appendingPathComponent("preview.png")
        func imageData(width: Int) -> Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: CGFloat(width), height: 3), format: format).pngData { context in
                UIColor.red.setFill()
                context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: 3))
            }
        }
        try imageData(width: 4).write(to: url)
        let entry = ClipboardEntry(items: [ClipboardPayloadItem(representations: [
            ClipboardRepresentation(type: UTType.fileURL.identifier, data: Data(url.absoluteString.utf8)),
        ])], ownedFiles: [ClipboardOwnedFile(name: "preview.png", relativePath: "preview.png")])
        let store = ClipboardHistoryStore(url: root.appendingPathComponent("clipboard.json"))
        _ = try await store.insert(entry)
        let preferencesName = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: preferencesName))
        defer { preferences.removePersistentDomain(forName: preferencesName) }
        let model = IOSClipboardModel(
            rootURL: root, settings: SyncedContentSettingsModel(mode: .localOnly), preferences: preferences
        )
        await model.load()
        let host = UIHostingController(rootView: ClipboardItemRow(entry: entry, model: model, onCopy: {}))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        let scale = host.traitCollection.displayScale
        func waitForThumbnail(width: Int) async -> Bool {
            await TestReadiness.wait {
                AttachmentThumbnailCache.shared.cachedImage(
                    for: url, size: AttachmentThumbnailCache.tileSize, scale: scale
                )?.width == width
            }
        }
        let initiallyLoaded = await waitForThumbnail(width: 4)
        XCTAssertTrue(initiallyLoaded)
        try FileManager.default.removeItem(at: url)
        try imageData(width: 16).write(to: url)
        await model.load()
        XCTAssertEqual(model.entries.map(\.id), [entry.id])
        let restored = await waitForThumbnail(width: 16)
        XCTAssertTrue(restored, "A mounted row must retry the same URL after its file is restored.")
    }
}

// MARK: - Shared menu and expandable-text transitions

@MainActor
private func mountTransitionWindow<Content: View>(_ content: Content) throws -> UIWindow {
    let host = UIHostingController(rootView: content.frame(maxWidth: .infinity, maxHeight: .infinity))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    host.view.layoutIfNeeded()
    return window
}

private struct GlassMenuTransitionView: View {
    @ObservedObject var probe: GlassMenuTransitionProbe
    var reducesMotion = false

    var body: some View {
        VStack {
            Spacer()
            Color.clear
                .frame(width: 44, height: 44)
                .glassMenu(
                    isPresented: $probe.isPresented, label: "Transition probe",
                    identifier: "transition-probe-menu",
                    sizeProbe: AnyView(Color.clear.frame(width: 200, height: 120)),
                    sourceFocus: { probe.recordSourceFocus($0) }
                ) { isInteractive in
                    GlassMenuTransitionContent(isInteractive: isInteractive, probe: probe)
                }
                .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassMenuHost()
        // Simulators may have Reduce Motion on. Each test chooses its transition path.
        .environment(\._accessibilityReduceMotion, reducesMotion)
    }
}

@MainActor
private final class ExpandableTextTransitionProbe: ObservableObject {
    nonisolated static let identifier = "expandable-transition-probe"
    nonisolated static func longText(_ name: String) -> String {
        (1...12).map { "\(name) line \($0) of a long snip" }.joined(separator: "\n")
    }

    @Published var content = SnipTextContent.literal(ExpandableTextTransitionProbe.longText("First"))
    @Published var expansionRequests = 0
    private(set) var activations = 0
    private(set) var heights: [CGFloat] = []
    /// What the hosted text reads for Reduce Motion, once the view appears.
    var reducesMotion: Bool?
    private var replacements = 0

    var height: CGFloat { heights.last ?? 0 }

    func activate() -> Bool {
        activations += 1
        return true
    }

    func record(height: CGFloat) { heights.append(height) }

    func replaceContent() {
        replacements += 1
        content = .literal(Self.longText(["Second", "Third", "Fourth"][(replacements - 1) % 3]))
    }
}

private struct ExpandableTextTransitionView: View {
    @ObservedObject var probe: ExpandableTextTransitionProbe
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ExpandableSnipText(
            content: probe.content, lineLimit: 2,
            expansionRequests: probe.expansionRequests,
            accessibilityIdentifier: ExpandableTextTransitionProbe.identifier,
            onActivate: { _ in probe.activate() }
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { probe.record(height: $0) }
        .onChange(of: reduceMotion, initial: true) { _, value in probe.reducesMotion = value }
        .frame(width: 300)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// SwiftUI builds its iOS accessibility tree only while an assistive client is active, which a
/// unit-test host lacks. UI-driving and snapshot tools turn on application accessibility
/// through these libAccessibility switches; the tests do the same for one test at a time.
@MainActor
private enum ApplicationAccessibility {
    private typealias Read = @convention(c) () -> Int32
    private typealias Write = @convention(c) (Int32) -> Void
    private static let libraryPath = "/usr/lib/libAccessibility.dylib"
    private static let switches = [
        (read: "_AXSApplicationAccessibilityEnabled", write: "_AXSApplicationAccessibilitySetEnabled", required: true),
        (read: "_AXSAutomationEnabled", write: "_AXSSetAutomationEnabled", required: false),
    ]

    static var isEnabled: Bool {
        guard let library = openLibrary(), let read: Read = symbol(switches[0].read, in: library) else { return false }
        return read() != 0
    }

    /// Turns the switches on and restores their previous values when `test` tears down.
    static func enable(for test: XCTestCase) throws {
        guard let library = openLibrary() else {
            throw TransitionTestFailure(description:
                "\(libraryPath) did not load (\(dlerror().map { String(cString: $0) } ?? "no dlerror")), "
                    + "so SwiftUI cannot expose its accessibility tree."
            )
        }
        var previous: [(write: String, value: Int32)] = []
        for flag in switches {
            guard let read: Read = symbol(flag.read, in: library),
                  let write: Write = symbol(flag.write, in: library) else {
                if flag.required {
                    throw TransitionTestFailure(description:
                        "\(libraryPath) has no \(flag.read) or \(flag.write), so application accessibility cannot be enabled."
                    )
                }
                continue
            }
            previous.append((write: flag.write, value: read()))
            write(1)
        }
        let restore = previous
        test.addTeardownBlock {
            await MainActor.run {
                guard let library = ApplicationAccessibility.openLibrary() else { return }
                for flag in restore {
                    if let write: Write = ApplicationAccessibility.symbol(flag.write, in: library) { write(flag.value) }
                }
            }
        }
    }

    private static func openLibrary() -> UnsafeMutableRawPointer? {
        let simulatorPath = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"].map { $0 + libraryPath }
        for path in [simulatorPath, libraryPath].compactMap({ $0 }) {
            if let library = dlopen(path, RTLD_NOW) { return library }
        }
        return nil
    }

    private static func symbol<Function>(_ name: String, in library: UnsafeMutableRawPointer) -> Function? {
        guard let address = dlsym(library, name) else { return nil }
        return unsafeBitCast(address, to: Function.self)
    }
}

@MainActor
private func renderedPixels(of view: UIView) -> [UInt8] {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 2
    let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
        _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
    }
    guard let data = image.cgImage?.dataProvider?.data else { return [] }
    return [UInt8](data as Data)
}

@MainActor
private struct HostedExpandableText {
    struct Interruption {
        let height: CGFloat
        let attempt: Int
    }

    private static let attempts = 3

    let probe: ExpandableTextTransitionProbe
    let window: UIWindow
    let hostView: UIView
    let collapsedHeight: CGFloat
    let collapsedRender: [UInt8]
    var fullHeight: CGFloat = 0

    /// Mounts the row, then expands and collapses it once to measure the full height and to
    /// check that a collapsed row renders the truncated preview again.
    static func mount(for test: XCTestCase) async throws -> HostedExpandableText {
        try ApplicationAccessibility.enable(for: test)
        // UIKit loads its accessibility support after the switch flips; mount the row afterward.
        try await Task.sleep(for: .milliseconds(300))
        let probe = ExpandableTextTransitionProbe()
        // CI runners may have Reduce Motion on, which makes the text toggle without animation.
        let window = try mountTransitionWindow(
            ExpandableTextTransitionView(probe: probe).environment(\._accessibilityReduceMotion, false)
        )
        let hostView = try XCTUnwrap(window.rootViewController?.view)
        _ = await TestReadiness.wait { probe.reducesMotion != nil }
        guard probe.reducesMotion == false else {
            window.isHidden = true
            throw TransitionTestFailure(description:
                "The hosted text reads Reduce Motion as \(String(describing: probe.reducesMotion)), "
                    + "so it would toggle without animation and never report a mid-animation height."
            )
        }
        let exposed = await TestReadiness.wait {
            hostView.layoutIfNeeded()
            return findButton(in: window, label: probe.content.accessibilityText) != nil && probe.height > 0
        }
        XCTAssertTrue(exposed, """
            The hosted expandable text should expose its accessibility button \
            (application accessibility on: \(ApplicationAccessibility.isEnabled), \
            host elements: \(hostView.accessibilityElements?.count ?? hostView.accessibilityElementCount())).
            """)
        try await Task.sleep(for: .milliseconds(300))
        // A clipped full text would drop this ellipsis, so the render comparison can see it.
        XCTAssertTrue(String(probe.content.presentation(lineLimit: 2).preview.characters).hasSuffix("…"))

        var text = HostedExpandableText(
            probe: probe, window: window, hostView: hostView,
            collapsedHeight: probe.height, collapsedRender: renderedPixels(of: hostView)
        )
        XCTAssertFalse(text.collapsedRender.isEmpty)
        try await text.activate()
        let expanded = await TestReadiness.wait {
            text.value == "Expanded" && probe.height > text.collapsedHeight * 2
        }
        XCTAssertTrue(expanded, "The row should expand on its own before the interruption tests.")
        try await Task.sleep(for: .milliseconds(400))
        text.fullHeight = probe.height
        XCTAssertNotEqual(
            renderedPixels(of: hostView), text.collapsedRender,
            "Rendering must capture the row's text, or the collapsed-render check proves nothing."
        )
        try await text.activate()
        let collapsed = await TestReadiness.wait { text.isCollapsed }
        XCTAssertTrue(collapsed, "The row should collapse on its own before the interruption tests.")
        let restored = await TestReadiness.wait { text.rendersCollapsedPreview }
        XCTAssertTrue(restored, "A collapsed row should render its truncated preview again.")
        return text
    }

    private static func findButton(in window: UIWindow, label: String) -> NSObject? {
        accessibilityButton(identifier: ExpandableTextTransitionProbe.identifier, label: label, in: window, depth: 0)
    }

    // SwiftUI exposes its nodes through the informal UIAccessibility container API.
    private static func accessibilityButton(
        identifier: String, label: String, in element: NSObject, depth: Int
    ) -> NSObject? {
        if (element as? UIAccessibilityIdentification)?.accessibilityIdentifier == identifier
            || (element.accessibilityLabel == label && element.accessibilityTraits.contains(.button)) {
            return element
        }
        guard depth < 48 else { return nil }
        var children = element.accessibilityElements ?? []
        if children.isEmpty {
            let count = element.accessibilityElementCount()
            if count > 0, count != NSNotFound {
                children = (0..<count).compactMap { element.accessibilityElement(at: $0) }
            }
        }
        if let view = element as? UIView {
            children.append(contentsOf: view.subviews.map { $0 as Any })
        }
        for case let child as NSObject in children {
            if let match = accessibilityButton(identifier: identifier, label: label, in: child, depth: depth + 1) {
                return match
            }
        }
        return nil
    }

    private var button: NSObject? { Self.findButton(in: window, label: probe.content.accessibilityText) }

    /// Activates the row and returns once its `onActivate` ran.
    func activate() async throws {
        let previous = probe.activations
        let button = try XCTUnwrap(self.button, "The expandable text left the accessibility tree.")
        _ = button.accessibilityActivate()
        guard await TestReadiness.wait(until: { probe.activations > previous }) else {
            throw TransitionTestFailure(description: "The accessibility activation did not reach the text's onActivate.")
        }
    }

    /// Presses the row and runs `interrupt` on the first reported height strictly between
    /// `start` and `end`, which only occurs while the reveal animates. If the press reaches
    /// `end` without such a frame, `interrupt` still runs, the row settles, and another attempt
    /// starts. When no attempt lands mid-animation, this throws.
    func pressAndInterrupt(
        from start: CGFloat, to end: CGFloat, settled: () -> Bool,
        with interrupt: () async throws -> Void
    ) async throws -> Interruption {
        let low = min(start, end) + 2
        let high = max(start, end) - 2
        var missedHeights: [[CGFloat]] = []
        for attempt in 1...Self.attempts {
            let firstReading = probe.heights.count
            try await activate()
            var interruptedAt: CGFloat?
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                let height = probe.height
                if height > low, height < high {
                    interruptedAt = height
                    break
                }
                if probe.heights.count > firstReading, abs(height - end) <= 1 { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            // Acting right after the check, with no suspension between, keeps the frame current.
            try await interrupt()
            if let interruptedAt { return Interruption(height: interruptedAt, attempt: attempt) }
            missedHeights.append(Array(probe.heights[firstReading...]))
            let didSettle = await TestReadiness.wait { settled() }
            XCTAssertTrue(didSettle, "The row should settle before the next interruption attempt.")
            try await Task.sleep(for: .milliseconds(400))
        }
        throw TransitionTestFailure(description:
            "No reported height fell strictly between \(start) and \(end) in \(Self.attempts) attempts "
                + "(heights per attempt: \(missedHeights)). The runner may report only end-state geometry."
        )
    }

    var value: String? { button?.accessibilityValue }

    var isCollapsed: Bool {
        value == "Collapsed" && abs(probe.height - collapsedHeight) <= 1
    }

    var isExpanded: Bool {
        value == "Expanded" && abs(probe.height - fullHeight) <= 1
    }

    /// Clipped full text has the same height and value, but its second line lacks the ellipsis.
    var rendersCollapsedPreview: Bool {
        renderedPixels(of: hostView) == collapsedRender
    }
}

@MainActor
final class SharedTransitionHostTests: XCTestCase {
    private let settleTime: Duration = .milliseconds(500)

    func testGlassMenuOpensInteractiveThenClosesAndFinishesOnce() async throws {
        let probe = GlassMenuTransitionProbe()
        let window = try mountTransitionWindow(GlassMenuTransitionView(probe: probe))
        defer { window.isHidden = true }

        probe.isPresented = true
        let opened = await TestReadiness.wait { probe.isInteractive }
        XCTAssertTrue(opened, "The menu should become interactive once it opens.")
        XCTAssertEqual(probe.finishCount, 0)

        probe.isPresented = false
        let closed = await TestReadiness.wait { !probe.isMounted && probe.finishCount > 0 }
        XCTAssertTrue(closed, "The menu should unmount and finish after it closes.")
        try await Task.sleep(for: settleTime)
        XCTAssertFalse(probe.isMounted)
        XCTAssertEqual(probe.interactiveValues.last, false)
        XCTAssertEqual(probe.finishCount, 1)
    }

    func testGlassMenuClosedWhileOpeningNeverBecomesInteractive() async throws {
        let probe = GlassMenuTransitionProbe()
        let window = try mountTransitionWindow(GlassMenuTransitionView(probe: probe))
        defer { window.isHidden = true }

        probe.dismissesWhenMounted = true
        probe.isPresented = true
        let closed = await TestReadiness.wait { probe.mounts > 0 && !probe.isMounted && probe.finishCount > 0 }
        XCTAssertTrue(closed, "A menu closed while opening should unmount and finish.")
        try await Task.sleep(for: settleTime)
        XCTAssertFalse(probe.isPresented)
        XCTAssertFalse(probe.isMounted)
        XCTAssertFalse(probe.everInteractive, "A menu closed while opening must not become interactive.")
        XCTAssertEqual(probe.finishCount, 1)
    }

    func testGlassMenuReopenedWhileClosingEndsOpenWithoutFinishing() async throws {
        let probe = GlassMenuTransitionProbe()
        let window = try mountTransitionWindow(GlassMenuTransitionView(probe: probe))
        defer { window.isHidden = true }

        probe.isPresented = true
        let opened = await TestReadiness.wait { probe.isInteractive }
        XCTAssertTrue(opened)

        probe.reopensWhenClosingStarts = true
        probe.isPresented = false
        let reopened = await TestReadiness.wait { !probe.reopensWhenClosingStarts && probe.isInteractive }
        XCTAssertTrue(reopened, "A menu reopened while closing should end open and interactive.")
        try await Task.sleep(for: settleTime)
        XCTAssertTrue(probe.isPresented)
        XCTAssertTrue(probe.isInteractive)
        XCTAssertEqual(probe.finishCount, 0, "The interrupted close must not finish the presentation.")
    }

    func testGlassMenuReopenedAfterClosingWithReduceMotionEndsOpenAndInteractive() async throws {
        let probe = GlassMenuTransitionProbe()
        let window = try mountTransitionWindow(GlassMenuTransitionView(probe: probe, reducesMotion: true))
        defer { window.isHidden = true }

        probe.isPresented = true
        let opened = await TestReadiness.wait { probe.isInteractive }
        XCTAssertTrue(opened)

        probe.isPresented = false
        let closed = await TestReadiness.wait { !probe.isMounted && probe.finishCount > 0 }
        XCTAssertTrue(closed)
        // SwiftUI can skip `onChange` for a reopen within about a millisecond of the close, sooner than any tap.
        try await Task.sleep(for: settleTime)
        probe.isPresented = true
        let reopened = await TestReadiness.wait { probe.isInteractive }
        XCTAssertTrue(reopened, "Without animation, a reopened menu should end open and interactive.")
        try await Task.sleep(for: settleTime)
        XCTAssertTrue(probe.isPresented)
        XCTAssertTrue(probe.isInteractive, "A shown menu must stay clickable.")
    }

    func testGlassMenuRapidTogglesEndClosed() async throws {
        let probe = GlassMenuTransitionProbe()
        let window = try mountTransitionWindow(GlassMenuTransitionView(probe: probe))
        defer { window.isHidden = true }

        for presented in [true, false, true, false] {
            probe.isPresented = presented
            try await Task.sleep(for: .milliseconds(20))
        }
        let closed = await TestReadiness.wait { !probe.isMounted && probe.finishCount > 0 }
        XCTAssertTrue(closed, "The last request was a close, so the menu should end closed.")
        let finishes = probe.finishCount
        try await Task.sleep(for: settleTime)
        XCTAssertFalse(probe.isPresented)
        XCTAssertFalse(probe.isMounted)
        XCTAssertFalse(probe.isInteractive)
        XCTAssertEqual(probe.finishCount, finishes, "Stale completions must not finish again.")
    }

    func testGlassMenuDismissedAsItStartsPresentingStillFinishes() async throws {
        let probe = GlassMenuTransitionProbe()
        let window = try mountTransitionWindow(GlassMenuTransitionView(probe: probe))
        defer { window.isHidden = true }

        // The source hands focus away in the same update that claims the host.
        // Dismissing there lands before the surface ever sees the presentation.
        probe.dismissesWhenSourceLosesFocus = true
        probe.isPresented = true
        let finished = await TestReadiness.wait { probe.finishCount > 0 }
        XCTAssertTrue(finished, "A dismissed presentation must release the host and return source focus.")
        try await Task.sleep(for: settleTime)
        XCTAssertFalse(probe.isPresented)
        XCTAssertFalse(probe.isMounted)
        XCTAssertFalse(probe.everInteractive)
        XCTAssertEqual(probe.finishCount, 1)
    }

    func testExpandableTextCollapsedDuringExpansionSettlesCollapsed() async throws {
        let text = try await HostedExpandableText.mount(for: self)
        defer { text.window.isHidden = true }
        let activations = text.probe.activations

        let interruption = try await text.pressAndInterrupt(
            from: text.collapsedHeight, to: text.fullHeight, settled: { text.isCollapsed }
        ) {
            try await text.activate()
        }
        XCTAssertGreaterThan(interruption.height, text.collapsedHeight + 2, "The collapse must land mid-expansion.")
        XCTAssertLessThan(interruption.height, text.fullHeight - 2, "The collapse must land mid-expansion.")

        let collapsed = await TestReadiness.wait { text.isCollapsed }
        XCTAssertTrue(collapsed, "Collapsing mid-expansion should settle collapsed.")
        try await Task.sleep(for: settleTime)
        XCTAssertTrue(text.isCollapsed)
        let restored = await TestReadiness.wait { text.rendersCollapsedPreview }
        XCTAssertTrue(restored, "The collapsed row must show its truncated preview, not clipped full text.")
        XCTAssertEqual(text.probe.activations, activations + 2 * interruption.attempt)
    }

    func testExpandableTextExpandedDuringCollapseSettlesExpanded() async throws {
        let text = try await HostedExpandableText.mount(for: self)
        defer { text.window.isHidden = true }
        try await text.activate()
        let expanded = await TestReadiness.wait { text.isExpanded }
        XCTAssertTrue(expanded)
        try await Task.sleep(for: settleTime)
        let activations = text.probe.activations

        let interruption = try await text.pressAndInterrupt(
            from: text.fullHeight, to: text.collapsedHeight, settled: { text.isExpanded }
        ) {
            try await text.activate()
        }
        XCTAssertGreaterThan(interruption.height, text.collapsedHeight + 2, "The expansion must land mid-collapse.")
        XCTAssertLessThan(interruption.height, text.fullHeight - 2, "The expansion must land mid-collapse.")

        let reexpanded = await TestReadiness.wait { text.isExpanded }
        XCTAssertTrue(reexpanded, "Expanding mid-collapse should settle at the full height.")
        try await Task.sleep(for: settleTime)
        XCTAssertTrue(text.isExpanded)
        XCTAssertEqual(text.probe.activations, activations + 2 * interruption.attempt)
    }

    func testTappingElsewhereOnTheRowExpandsAndCollapsesTheText() async throws {
        let text = try await HostedExpandableText.mount(for: self)
        defer { text.window.isHidden = true }

        text.probe.expansionRequests += 1
        let expanded = await TestReadiness.wait { text.isExpanded }
        XCTAssertTrue(expanded, "A tap on the row should show the full text.")
        try await Task.sleep(for: settleTime)

        text.probe.expansionRequests += 1
        let collapsed = await TestReadiness.wait { text.isCollapsed }
        XCTAssertTrue(collapsed, "A second tap on the row should collapse the text.")
    }

    func testExpandableTextContentChangeDuringExpansionResetsCollapsed() async throws {
        let text = try await HostedExpandableText.mount(for: self)
        defer { text.window.isHidden = true }
        let activations = text.probe.activations

        let interruption = try await text.pressAndInterrupt(
            from: text.collapsedHeight, to: text.fullHeight, settled: { text.isCollapsed }
        ) {
            text.probe.replaceContent()
        }
        XCTAssertGreaterThan(interruption.height, text.collapsedHeight + 2, "The new content must land mid-expansion.")
        XCTAssertLessThan(interruption.height, text.fullHeight - 2, "The new content must land mid-expansion.")

        let collapsed = await TestReadiness.wait { text.isCollapsed }
        XCTAssertTrue(collapsed, "New content should reset the text to collapsed.")
        try await Task.sleep(for: settleTime)
        XCTAssertTrue(text.isCollapsed)
        XCTAssertEqual(text.probe.activations, activations + interruption.attempt)
    }
}

@MainActor
final class GlassMenuDragSelectionTests: XCTestCase {
    private let first = UUID()
    private let second = UUID()
    private let hidden = UUID()
    private var ticks = 0

    /// Two 44-point rows two points apart in an open menu whose visible rows end at y = 100, and a third row scrolled out of view.
    /// The menu's heading sits above the rows from y = -40, and its bottom inset runs to y = 108.
    private func menu() -> GlassMenuDragSelection<UUID> {
        let selection = GlassMenuDragSelection<UUID>()
        selection.selectionChanged = { [unowned self] in ticks += 1 }
        selection.setVisibleFrame(CGRect(x: 10, y: 0, width: 200, height: 100))
        selection.setPanelFrame(CGRect(x: 10, y: -40, width: 200, height: 148))
        selection.setRowFrame(CGRect(x: 16, y: 0, width: 188, height: 44), for: first)
        selection.setRowFrame(CGRect(x: 16, y: 46, width: 188, height: 44), for: second)
        selection.setRowFrame(CGRect(x: 16, y: 120, width: 188, height: 44), for: hidden)
        selection.setInteractive(true)
        XCTAssertTrue(selection.beginPress())
        return selection
    }

    func testDraggingAcrossRowsTicksOncePerRowAndReleaseChoosesTheLast() {
        let selection = menu()
        selection.track(to: CGPoint(x: 100, y: 200))
        XCTAssertNil(selection.highlighted, "Below the menu highlights nothing.")
        selection.track(to: CGPoint(x: 100, y: 20))
        XCTAssertEqual(selection.highlighted, first)
        selection.track(to: CGPoint(x: 150, y: 30))
        selection.track(to: CGPoint(x: 12, y: 44.5))
        XCTAssertEqual(selection.highlighted, first, "Moving within a row, its edge or the gap keeps the highlight.")
        selection.track(to: CGPoint(x: 100, y: 60))
        XCTAssertEqual(selection.highlighted, second)
        XCTAssertEqual(ticks, 2)
        XCTAssertEqual(selection.release(), .choose(second))
        XCTAssertNil(selection.highlighted)
        XCTAssertEqual(selection.release(), .stayOpen, "A release is consumed once.")
        selection.track(to: CGPoint(x: 100, y: 20))
        XCTAssertNil(selection.highlighted, "After release the press no longer tracks.")
    }

    func testDraggingOffTheMenuAndReleasingCancels() {
        let selection = menu()
        selection.track(to: CGPoint(x: 100, y: 20))
        selection.track(to: CGPoint(x: 100, y: -60))
        XCTAssertNil(selection.highlighted)
        XCTAssertEqual(selection.release(), .cancel)
    }

    func testLiftingOnTheHeadingOrBottomInsetAfterReachingTheRowsLeavesItOpen() {
        let selection = menu()
        selection.track(to: CGPoint(x: 100, y: 20))
        selection.track(to: CGPoint(x: 100, y: -20))
        XCTAssertNil(selection.highlighted, "The heading isn't a row.")
        XCTAssertEqual(selection.release(), .stayOpen)

        selection.endPress()
        XCTAssertTrue(selection.beginPress())
        selection.track(to: CGPoint(x: 100, y: 60))
        selection.track(to: CGPoint(x: 100, y: 104))
        XCTAssertNil(selection.highlighted, "The bottom inset isn't a row.")
        XCTAssertEqual(selection.release(), .stayOpen)
    }

    func testLiftingBeforeReachingTheRowsOrInsideTheMenuBetweenRowsLeavesItOpen() {
        let selection = menu()
        selection.track(to: CGPoint(x: 260, y: 300))
        XCTAssertEqual(selection.release(), .stayOpen)

        selection.endPress()
        XCTAssertTrue(selection.beginPress())
        selection.track(to: CGPoint(x: 100, y: 20))
        selection.track(to: CGPoint(x: 100, y: 95))
        XCTAssertNil(selection.highlighted, "Below the last row, inside the menu.")
        XCTAssertEqual(selection.release(), .stayOpen)
    }

    func testRowsCantBeChosenUntilTheMenuFinishesOpening() {
        let selection = menu()
        selection.setInteractive(false)
        selection.track(to: CGPoint(x: 100, y: 20))
        XCTAssertNil(selection.highlighted)
        XCTAssertEqual(selection.release(), .stayOpen, "Lifting while the menu opens chooses nothing.")
        XCTAssertEqual(ticks, 0)

        selection.endPress()
        XCTAssertTrue(selection.beginPress())
        selection.track(to: CGPoint(x: 100, y: 20))
        selection.setInteractive(true)
        XCTAssertEqual(selection.highlighted, first, "A resting finger is matched once the menu opens.")
        XCTAssertEqual(ticks, 1)
        XCTAssertEqual(selection.release(), .choose(first))
    }

    func testTheHighlightFollowsRowsThatMoveUnderARestingFinger() {
        let selection = menu()
        selection.track(to: CGPoint(x: 100, y: 20))
        selection.setRowFrame(CGRect(x: 16, y: 0, width: 188, height: 44), for: second)
        selection.setRowFrame(CGRect(x: 16, y: 46, width: 188, height: 44), for: first)
        XCTAssertEqual(selection.highlighted, second)
        XCTAssertEqual(ticks, 2)
        selection.setVisibleFrame(CGRect(x: 10, y: 30, width: 200, height: 100))
        XCTAssertNil(selection.highlighted, "A row scrolled out from under the finger isn't highlighted.")
        selection.setVisibleFrame(CGRect(x: 10, y: 0, width: 200, height: 100))
        XCTAssertEqual(selection.highlighted, second)
        XCTAssertEqual(ticks, 3)
        selection.setRowFrame(nil, for: second)
        XCTAssertNil(selection.highlighted, "A removed row is no longer highlighted.")
        XCTAssertEqual(selection.release(), .stayOpen)
    }

    func testAPressDismissedElsewhereStopsTrackingAndCantReopen() {
        let selection = menu()
        selection.track(to: CGPoint(x: 100, y: 20))
        selection.stopTracking()
        XCTAssertNil(selection.highlighted)
        XCTAssertFalse(selection.beginPress(), "The same press can't open the menu again.")
        selection.track(to: CGPoint(x: 100, y: 60))
        XCTAssertNil(selection.highlighted)
        XCTAssertEqual(selection.release(), .stayOpen)
        selection.endPress()
        XCTAssertTrue(selection.beginPress(), "The next press can.")
    }

    func testRestingAgainstAnEdgeWithHiddenRowsAsksToScrollThem() {
        let selection = menu()
        selection.track(to: CGPoint(x: 100, y: 60))
        XCTAssertNil(selection.scrollEdge)
        selection.track(to: CGPoint(x: 100, y: 90))
        XCTAssertEqual(selection.scrollEdge, .bottom)
        XCTAssertEqual(selection.scrollStep(toward: .bottom), hidden)
        XCTAssertNil(selection.nextHiddenRow(toward: .top))
        selection.track(to: CGPoint(x: 100, y: 50))
        XCTAssertNil(selection.scrollStep(toward: .bottom), "A wait that ends after the finger left the edge scrolls nothing.")
        selection.track(to: CGPoint(x: 100, y: 10))
        XCTAssertNil(selection.scrollEdge, "Nothing is hidden above.")
        selection.setRowFrame(CGRect(x: 16, y: 56, width: 188, height: 44), for: hidden)
        selection.track(to: CGPoint(x: 100, y: 90))
        XCTAssertNil(selection.scrollEdge, "Once every row shows, there is nothing to scroll.")
    }
}
