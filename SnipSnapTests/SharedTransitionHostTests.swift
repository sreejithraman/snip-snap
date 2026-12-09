import XCTest
import AppKit
import Combine
import SwiftUI
@testable import SnipSnap

// MARK: - Shared menu and expandable-text transitions

@MainActor
private func mountTransitionPanel<Content: View>(_ content: Content) async throws -> SnipSnapPanel {
    let controller = NSHostingController(rootView: content.frame(maxWidth: .infinity, maxHeight: .infinity))
    controller.sizingOptions = []
    let panel = SnipSnapPanel.make(contentViewController: controller, frameAutosaveName: nil)
    panel.makeKeyAndOrderFront(nil)
    try await Task.sleep(for: .milliseconds(100))
    return panel
}

@MainActor
private final class GlassMenuTransitionProbe: ObservableObject {
    @Published var isPresented = false
    var dismissesWhenMounted = false
    var reopensWhenClosingStarts = false
    /// Without animation a menu closes in one update, so it unmounts without first turning
    /// non-interactive. That unmount is where its close starts.
    var closingStartsAtUnmount = false
    var dismissesWhenSourceLosesFocus = false
    private(set) var interactiveValues: [Bool] = []
    private(set) var mounts = 0
    private(set) var unmounts = 0
    private(set) var sourceFocusCalls: [Bool] = []

    var isMounted: Bool { mounts > unmounts }
    var isInteractive: Bool { isMounted && interactiveValues.last == true }
    var everInteractive: Bool { interactiveValues.contains(true) }
    /// The source regains focus exactly when its presentation finishes.
    var finishCount: Int { sourceFocusCalls.filter { $0 }.count }

    func recordMount() {
        mounts += 1
        if dismissesWhenMounted {
            dismissesWhenMounted = false
            isPresented = false
        }
    }

    func recordUnmount() {
        unmounts += 1
        if closingStartsAtUnmount, reopensWhenClosingStarts {
            reopensWhenClosingStarts = false
            isPresented = true
        }
    }

    func recordInteractive(_ interactive: Bool) {
        let wasInteractive = interactiveValues.last == true
        interactiveValues.append(interactive)
        if wasInteractive, !interactive, reopensWhenClosingStarts {
            reopensWhenClosingStarts = false
            isPresented = true
        }
    }

    func recordSourceFocus(_ focused: Bool) {
        sourceFocusCalls.append(focused)
        if !focused, dismissesWhenSourceLosesFocus {
            dismissesWhenSourceLosesFocus = false
            isPresented = false
        }
    }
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
        // CI runners may have Reduce Motion on. Each test chooses its transition path.
        .environment(\._accessibilityReduceMotion, reducesMotion)
    }
}

private struct GlassMenuTransitionContent: View {
    let isInteractive: Bool
    let probe: GlassMenuTransitionProbe

    var body: some View {
        Color.clear
            .frame(width: 200, height: 120)
            .onAppear { probe.recordMount() }
            .onDisappear { probe.recordUnmount() }
            .onChange(of: isInteractive, initial: true) { _, interactive in
                probe.recordInteractive(interactive)
            }
    }
}

private struct TransitionTestFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
private final class ExpandableTextTransitionProbe: ObservableObject {
    nonisolated static let identifier = "expandable-transition-probe"
    nonisolated static func longText(_ name: String) -> String {
        (1...12).map { "\(name) line \($0) of a long snip" }.joined(separator: "\n")
    }

    @Published var content = SnipTextContent.literal(ExpandableTextTransitionProbe.longText("First"))
    private(set) var activationTimes: [ContinuousClock.Instant] = []
    private var replacements = 0
    var height: CGFloat = 0
    /// What the hosted text reads for Reduce Motion, once the view appears.
    var reducesMotion: Bool?

    var activations: Int { activationTimes.count }

    func activate() -> Bool {
        activationTimes.append(ContinuousClock.now)
        return true
    }

    func replaceContent() -> ContinuousClock.Instant {
        replacements += 1
        let replacedAt = ContinuousClock.now
        content = .literal(Self.longText(["Second", "Third", "Fourth"][(replacements - 1) % 3]))
        return replacedAt
    }
}

private struct ExpandableTextTransitionView: View {
    @ObservedObject var probe: ExpandableTextTransitionProbe
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ExpandableSnipText(
            content: probe.content, lineLimit: 2,
            accessibilityIdentifier: ExpandableTextTransitionProbe.identifier,
            onActivate: { _ in probe.activate() }
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { probe.height = $0 }
        .onChange(of: reduceMotion, initial: true) { _, value in probe.reducesMotion = value }
        .frame(width: 300)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

@MainActor
private struct HostedExpandableText {
    struct Interruption {
        let gap: Duration
        let attempt: Int
    }

    /// `.snappy(duration: 0.18)` cannot finish sooner than this after the write that starts it.
    static let animationFloor: Duration = .milliseconds(180)
    private static let interruptionBudget: Duration = .milliseconds(150)
    private static let attempts = 3

    let probe: ExpandableTextTransitionProbe
    let panel: SnipSnapPanel
    let accessibility: MountedAccessibility
    let collapsedHeight: CGFloat

    static func mount() async throws -> HostedExpandableText {
        let probe = ExpandableTextTransitionProbe()
        // CI runners may have Reduce Motion on, which makes the text toggle without animation.
        let panel = try await mountTransitionPanel(
            ExpandableTextTransitionView(probe: probe).environment(\._accessibilityReduceMotion, false)
        )
        _ = await waitForTransition { probe.reducesMotion != nil }
        guard probe.reducesMotion == false else {
            panel.orderOut(nil)
            throw TransitionTestFailure(description:
                "The hosted text reads Reduce Motion as \(String(describing: probe.reducesMotion)), "
                    + "so it would toggle without animation and nothing could be interrupted."
            )
        }
        let accessibility = try MountedAccessibility(root: try XCTUnwrap(panel.contentView))
        _ = try await accessibility.button(identifier: ExpandableTextTransitionProbe.identifier)
        _ = await waitForTransition { probe.height > 0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(probe.height, 0)
        return HostedExpandableText(
            probe: probe, panel: panel, accessibility: accessibility, collapsedHeight: probe.height
        )
    }

    /// Returns when the text's `onActivate` ran for this press.
    @discardableResult
    func activate() async throws -> ContinuousClock.Instant {
        let previous = probe.activations
        let button = try await accessibility.button(identifier: ExpandableTextTransitionProbe.identifier)
        XCTAssertTrue(accessibility.press(button), "The expandable text should accept an accessibility press.")
        guard await waitForTransition(within: .seconds(2), until: { probe.activations > previous }) else {
            throw TransitionTestFailure(description: "The accessibility press did not reach the text's onActivate.")
        }
        return probe.activationTimes[previous]
    }

    /// Presses the text, then runs `interrupt` a frame or two later. With Reduce Motion pinned off
    /// in the host, the gap check shows `interrupt` acted before a real 0.18 s animation could
    /// finish. Mac renders opening like open and closing like closed, and its row geometry may
    /// report only end values, so nothing here shows the first transition still pending. Proof
    /// that stale completions are ignored comes from the iOS tests, which run the same
    /// `toggleExpansion`/`settleExpansion` code and act on mid-animation heights; these tests
    /// prove ordering and Mac rendering. A slow runner gets another attempt
    /// after the row settles; when no attempt lands in time, this throws.
    func pressAndInterrupt(
        settled: () async throws -> Bool,
        with interrupt: () async throws -> ContinuousClock.Instant
    ) async throws -> Interruption {
        var gaps: [Duration] = []
        for attempt in 1...Self.attempts {
            let pressedAt = try await activate()
            try await Task.sleep(for: .milliseconds(32))
            let gap = try await interrupt() - pressedAt
            if gap < Self.interruptionBudget { return Interruption(gap: gap, attempt: attempt) }
            gaps.append(gap)
            let didSettle = try await waitUntil(settled)
            XCTAssertTrue(didSettle, "The row should settle before the next interruption attempt.")
            try await Task.sleep(for: .milliseconds(300))
        }
        throw TransitionTestFailure(description:
            "No attempt interrupted within \(Self.interruptionBudget) of the press (gaps: \(gaps)); the runner is too slow."
        )
    }

    func value() async throws -> String? {
        let button = try await accessibility.button(identifier: ExpandableTextTransitionProbe.identifier)
        return accessibility.value(of: button)
    }

    func isCollapsed() async throws -> Bool {
        try await value() == "Collapsed" && abs(probe.height - collapsedHeight) <= 1
    }

    func isExpanded() async throws -> Bool {
        try await value() == "Expanded" && probe.height > collapsedHeight * 2
    }

    func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

@MainActor
final class SharedTransitionHostTests: XCTestCase {
    private let settleTime: Duration = .milliseconds(500)

    func testGlassMenuOpensInteractiveThenClosesAndFinishesOnce() async throws {
        let probe = GlassMenuTransitionProbe()
        let panel = try await mountTransitionPanel(GlassMenuTransitionView(probe: probe))
        defer { panel.orderOut(nil) }

        probe.isPresented = true
        let opened = await waitForTransition { probe.isInteractive }
        XCTAssertTrue(opened, "The menu should become interactive once it opens.")
        XCTAssertEqual(probe.finishCount, 0)

        probe.isPresented = false
        let closed = await waitForTransition { !probe.isMounted && probe.finishCount > 0 }
        XCTAssertTrue(closed, "The menu should unmount and finish after it closes.")
        try await Task.sleep(for: settleTime)
        XCTAssertFalse(probe.isMounted)
        XCTAssertEqual(probe.interactiveValues.last, false)
        XCTAssertEqual(probe.finishCount, 1)
    }

    func testGlassMenuClosedWhileOpeningNeverBecomesInteractive() async throws {
        let probe = GlassMenuTransitionProbe()
        let panel = try await mountTransitionPanel(GlassMenuTransitionView(probe: probe))
        defer { panel.orderOut(nil) }

        probe.dismissesWhenMounted = true
        probe.isPresented = true
        let closed = await waitForTransition { probe.mounts > 0 && !probe.isMounted && probe.finishCount > 0 }
        XCTAssertTrue(closed, "A menu closed while opening should unmount and finish.")
        try await Task.sleep(for: settleTime)
        XCTAssertFalse(probe.isPresented)
        XCTAssertFalse(probe.isMounted)
        XCTAssertFalse(probe.everInteractive, "A menu closed while opening must not become interactive.")
        XCTAssertEqual(probe.finishCount, 1)
    }

    func testGlassMenuReopenedWhileClosingEndsOpenWithoutFinishing() async throws {
        let probe = GlassMenuTransitionProbe()
        let panel = try await mountTransitionPanel(GlassMenuTransitionView(probe: probe))
        defer { panel.orderOut(nil) }

        probe.isPresented = true
        let opened = await waitForTransition { probe.isInteractive }
        XCTAssertTrue(opened)

        probe.reopensWhenClosingStarts = true
        probe.isPresented = false
        let reopened = await waitForTransition { !probe.reopensWhenClosingStarts && probe.isInteractive }
        XCTAssertTrue(reopened, "A menu reopened while closing should end open and interactive.")
        try await Task.sleep(for: settleTime)
        XCTAssertTrue(probe.isPresented)
        XCTAssertTrue(probe.isInteractive)
        XCTAssertEqual(probe.finishCount, 0, "The interrupted close must not finish the presentation.")
    }

    func testGlassMenuReopenedWhileClosingWithReduceMotionEndsOpenAndInteractive() async throws {
        let probe = GlassMenuTransitionProbe()
        let panel = try await mountTransitionPanel(GlassMenuTransitionView(probe: probe, reducesMotion: true))
        defer { panel.orderOut(nil) }

        probe.isPresented = true
        let opened = await waitForTransition { probe.isInteractive }
        XCTAssertTrue(opened)

        probe.closingStartsAtUnmount = true
        probe.reopensWhenClosingStarts = true
        probe.isPresented = false
        let reopened = await waitForTransition { !probe.reopensWhenClosingStarts && probe.isInteractive }
        XCTAssertTrue(reopened, "Without animation, a menu reopened while closing should still end open and interactive.")
        try await Task.sleep(for: settleTime)
        XCTAssertTrue(probe.isPresented)
        XCTAssertTrue(probe.isInteractive, "A shown menu must stay clickable.")
    }

    func testGlassMenuRapidTogglesEndClosed() async throws {
        let probe = GlassMenuTransitionProbe()
        let panel = try await mountTransitionPanel(GlassMenuTransitionView(probe: probe))
        defer { panel.orderOut(nil) }

        for presented in [true, false, true, false] {
            probe.isPresented = presented
            try await Task.sleep(for: .milliseconds(20))
        }
        let closed = await waitForTransition { !probe.isMounted && probe.finishCount > 0 }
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
        let panel = try await mountTransitionPanel(GlassMenuTransitionView(probe: probe))
        defer { panel.orderOut(nil) }

        // The source hands focus away in the same update that claims the host.
        // Dismissing there lands before the surface ever sees the presentation.
        probe.dismissesWhenSourceLosesFocus = true
        probe.isPresented = true
        let finished = await waitForTransition(within: .seconds(5)) { probe.finishCount > 0 }
        XCTAssertTrue(finished, "A dismissed presentation must release the host and return source focus.")
        try await Task.sleep(for: settleTime)
        XCTAssertFalse(probe.isPresented)
        XCTAssertFalse(probe.isMounted)
        XCTAssertFalse(probe.everInteractive)
        XCTAssertEqual(probe.finishCount, 1)
    }

    func testExpandableTextCollapsedDuringExpansionSettlesCollapsed() async throws {
        let text = try await HostedExpandableText.mount()
        defer { text.panel.orderOut(nil) }
        let startsCollapsed = try await text.isCollapsed()
        XCTAssertTrue(startsCollapsed)

        let interruption = try await text.pressAndInterrupt(settled: { try await text.isCollapsed() }) {
            try await text.activate()
        }
        XCTAssertLessThan(interruption.gap, HostedExpandableText.animationFloor, "The collapse must land mid-expansion.")

        let collapsed = try await text.waitUntil { try await text.isCollapsed() }
        XCTAssertTrue(collapsed, "Collapsing mid-expansion should settle collapsed.")
        try await Task.sleep(for: settleTime)
        let staysCollapsed = try await text.isCollapsed()
        XCTAssertTrue(staysCollapsed)
        XCTAssertEqual(text.probe.activations, 2 * interruption.attempt)
    }

    func testExpandableTextExpandedDuringCollapseSettlesExpanded() async throws {
        let text = try await HostedExpandableText.mount()
        defer { text.panel.orderOut(nil) }
        try await text.activate()
        let expanded = try await text.waitUntil { try await text.isExpanded() }
        XCTAssertTrue(expanded)
        try await Task.sleep(for: settleTime)
        let expandedHeight = text.probe.height
        let isAtExpandedHeight: () async throws -> Bool = {
            try await text.isExpanded() && abs(text.probe.height - expandedHeight) <= 1
        }

        let interruption = try await text.pressAndInterrupt(settled: isAtExpandedHeight) {
            try await text.activate()
        }
        XCTAssertLessThan(interruption.gap, HostedExpandableText.animationFloor, "The expansion must land mid-collapse.")

        let reexpanded = try await text.waitUntil(isAtExpandedHeight)
        XCTAssertTrue(reexpanded, "Expanding mid-collapse should settle at the full height.")
        try await Task.sleep(for: settleTime)
        let staysExpanded = try await text.isExpanded()
        XCTAssertTrue(staysExpanded)
        XCTAssertEqual(text.probe.height, expandedHeight, accuracy: 1)
        XCTAssertEqual(text.probe.activations, 1 + 2 * interruption.attempt)
    }

    func testExpandableTextContentChangeDuringExpansionResetsCollapsed() async throws {
        let text = try await HostedExpandableText.mount()
        defer { text.panel.orderOut(nil) }

        let interruption = try await text.pressAndInterrupt(settled: { try await text.isCollapsed() }) {
            text.probe.replaceContent()
        }
        XCTAssertLessThan(interruption.gap, HostedExpandableText.animationFloor, "The new content must land mid-expansion.")

        let collapsed = try await text.waitUntil { try await text.isCollapsed() }
        XCTAssertTrue(collapsed, "New content should reset the text to collapsed.")
        try await Task.sleep(for: settleTime)
        let staysCollapsed = try await text.isCollapsed()
        XCTAssertTrue(staysCollapsed)
        XCTAssertEqual(text.probe.activations, interruption.attempt)
    }
}
