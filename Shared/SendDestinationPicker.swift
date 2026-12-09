import SnipSnapCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

enum ListDestinationPurpose {
    case send
    case move(sourceListIDs: Set<UUID>)

    var title: String {
        switch self {
        case .send: String(localized: "Send to List")
        case .move: String(localized: "Move to List")
        }
    }

    func destinations(in lists: [SnipList]) -> [SnipList] {
        switch self {
        case .send: lists
        case .move(let sourceListIDs):
            lists.filter { list in
                !sourceListIDs.isEmpty && !sourceListIDs.allSatisfy { $0 == list.id }
            }
        }
    }
}

struct ListDestinationLabel: View {
    @Environment(\.self) private var environment
    let list: SnipList
    /// System menus draw only images, so their letters are rendered at a fixed size.
    var isSystemMenuItem = false

    var body: some View {
        Label {
            Text(list.displayName)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            if isSystemMenuItem {
                list.menuMarkImage(in: environment)
                    .foregroundStyle(list.accent.color)
                    .frame(width: 24)
            } else {
                SnipListMarkView(list: list, diameter: 20)
            }
        }
        .labelStyle(.titleAndIcon)
    }
}

struct AppMorphingSendControl: View {
    let sourceID: UUID
    let isEnabled: Bool
    var usesRootSurface = true
    var projectsClosedButton = true
    let tint: Color
    let labelColor: Color
    let size: CGSize
    var minimumHitHeight: CGFloat = 0
    let iconLength: CGFloat
    let destinations: [SnipList]
    @Binding var isPresented: Bool
    let send: () -> Void
    let choose: (UUID) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var isInteractionEnabled
    @AccessibilityFocusState private var sendIsAccessibilityFocused: Bool
    @State private var dragSelection = GlassMenuDragSelection<UUID>()
#if os(iOS)
    @Environment(\.glassMenuSelectionFeedback) private var selectionFeedback
    @GestureState private var isTrackingPress = false
#endif

    private var projectsButton: Bool {
        isEnabled && isInteractionEnabled && usesRootSurface
            && (projectsClosedButton || isPresented)
    }

    private var controlSize: CGSize {
        CGSize(width: size.width, height: max(size.height, minimumHitHeight))
    }

    var body: some View {
        Group {
            if projectsButton {
                // Keep the live button and menu outside the input's clipping,
                // while reserving the button's original composer slot.
                Color.clear
            } else {
                button
            }
        }
        .frame(width: controlSize.width, height: controlSize.height)
#if os(iOS)
        // The press stays on this slot, which keeps its identity while the button moves above the menu.
        // The button still handles taps; once the menu opens it leaves this slot, so lifting can't also send.
        .simultaneousGesture(pressAndDrag, including: canChoose ? .all : .subviews)
        .onChange(of: isTrackingPress) { _, tracking in if !tracking { dragSelection.endPress() } }
#endif
        .glassMenu(
            sourceID: sourceID, isPresented: $isPresented,
            label: ListDestinationPurpose.send.title, identifier: "composer-send-picker",
            isAvailable: isEnabled && isInteractionEnabled && usesRootSurface,
            projectedControl: projectsButton ? AnyView(button) : nil,
            sizeProbe: AnyView(SendPickerMeasure(destinations: destinations)),
            sourceFocus: { sendIsAccessibilityFocused = $0 }
        ) { isInteractive in
            SendPickerPanel(destinations: destinations, isPresented: isPresented, dragSelection: dragSelection,
                            choose: choose, cancel: { isPresented = false }, isInteractive: isInteractive)
        }
        .onChange(of: isEnabled) { _, enabled in if !enabled { isPresented = false } }
        .onChange(of: isInteractionEnabled) { _, enabled in if !enabled { isPresented = false } }
        .onChange(of: usesRootSurface) { _, available in if !available { isPresented = false } }
        .onChange(of: destinations.map(\.id)) { _, ids in if ids.isEmpty { isPresented = false } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { isPresented = false } }
        .onChange(of: isPresented) { _, presented in
            if presented { sendIsAccessibilityFocused = false } else { dragSelection.stopTracking() }
        }
    }

    private var button: some View {
        Button(action: activate) {
            Image(systemName: isPresented ? "xmark" : "arrow.up")
                .font(.system(size: iconLength, weight: .semibold))
                .contentTransition(reduceMotion ? .identity : .opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isPresented)
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? labelColor : SnipSnapTheme.disabledActionGlassLabel)
        .glassEffect(.regular.tint(isEnabled ? tint : SnipSnapTheme.disabledActionGlassTint), in: Capsule())
        .frame(width: controlSize.width, height: controlSize.height)
        .contentShape(Rectangle())
        .disabled(!isEnabled)
        .accessibilityLabel(isPresented ? "Cancel Send to List" : "Send Snip")
        .accessibilityIdentifier(isPresented ? "composer-send-dismiss" : "composer-send")
        .accessibilityFocused($sendIsAccessibilityFocused)
#if os(macOS)
        .highPriorityGesture(
            LongPressGesture(minimumDuration: 0.45)
                .exclusively(before: TapGesture())
                .onEnded { result in
                    switch result {
                    case .first: open()
                    case .second: send()
                    }
                },
            including: isPresented ? .subviews : .all
        )
#endif
        .accessibilityHint("Press and hold to send to another list", isEnabled: !isPresented && !destinations.isEmpty)
        .accessibilityActions {
            if !isPresented && !destinations.isEmpty { Button("Send to List", action: open) }
        }
#if os(macOS)
        .help(isPresented ? "Cancel Send to List (Escape)" : "Send Snip (Return); hold or press ⌘Return to choose a list")
#endif
    }

#if os(iOS)
    /// Like a system menu: hold to open, slide across the destinations, and lift on one to send there.
    private var pressAndDrag: some Gesture {
        LongPressGesture(minimumDuration: 0.45)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .updating($isTrackingPress) { value, tracking, _ in
                if case .second(true, _) = value { tracking = true }
            }
            .onChanged { value in
                guard case .second(true, let drag) = value else { return }
                // One press opens the menu once; if something else dismisses it, the press stops choosing.
                if dragSelection.beginPress() {
                    // Ready the tick before the first row, and again after each one, so a slow slide's ticks aren't late.
                    selectionFeedback?.prepare()
                    dragSelection.selectionChanged = selectionFeedback.map { feedback in
                        { feedback.changed(); feedback.prepare() }
                    }
                    open()
                }
                if let drag { dragSelection.track(to: drag.location) }
            }
            .onEnded { value in
                if case .second(true, let drag) = value { release(at: drag?.location) }
            }
    }

    private func release(at location: CGPoint?) {
        if let location { dragSelection.track(to: location) }
        switch dragSelection.release() {
        case .choose(let id): choose(id)
        case .cancel: isPresented = false
        case .stayOpen: break
        }
    }
#endif

    private func activate() {
        if isPresented { isPresented = false } else { send() }
    }

    /// On iOS a hold either opens the menu or, when it can't open, acts as a plain button press.
    private var canChoose: Bool {
        isEnabled && isInteractionEnabled && usesRootSurface && !destinations.isEmpty
    }

    private func open() {
        guard canChoose else { return }
        isPresented = true
    }
}

private struct SendPickerMeasure: View {
    let destinations: [SnipList]

    var body: some View {
        VStack(spacing: 0) {
            SendPickerHeading()
            VStack(spacing: 2) {
                ForEach(destinations) { list in
                    Button {} label: { ListDestinationLabel(list: list) }
                }
            }
            .buttonStyle(GlassMenuActionStyle())
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
    }
}

private struct SendPickerHeading: View {
    var body: some View {
        Text(ListDestinationPurpose.send.title)
            .appFont(.subheadline, weight: .semibold)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SnipSnapSpacing.cardContentInset)
            .padding(.top, 12)
            .padding(.bottom, 8)
    }
}

private struct SendPickerPanel: View {
    let destinations: [SnipList]
    let isPresented: Bool
    let dragSelection: GlassMenuDragSelection<UUID>
    let choose: (UUID) -> Void
    let cancel: () -> Void
    let isInteractive: Bool
    @State private var selection: UUID?
    @AccessibilityFocusState private var titleIsAccessibilityFocused: Bool
#if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
#endif
#if os(macOS)
    private static let passthroughCommandKeys: Set<String> = ["q", "w", "h"]
    @State private var typedPrefix = ""
    @State private var lastTypedAt = Date.distantPast
#endif

    var body: some View {
        VStack(spacing: 0) {
            SendPickerHeading()
                .accessibilityFocused($titleIsAccessibilityFocused)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(destinations) { list in
                            Button { choose(list.id) } label: {
                                ListDestinationLabel(list: list)
                            }
                            .buttonStyle(GlassMenuActionStyle(
                                isHighlighted: selection == list.id || dragSelection.highlighted == list.id
                            ))
                            .foregroundStyle(.primary)
                            .accessibilityLabel(list.displayName)
                            .accessibilityIdentifier("composer-send-to-\(list.id.uuidString)")
                            .id(list.id)
#if os(macOS)
                            .onHover { if $0 { selection = list.id } }
#else
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                dragSelection.setRowFrame($0, for: list.id)
                            }
                            .onDisappear { dragSelection.setRowFrame(nil, for: list.id) }
#endif
                        }
                    }
                }
                .scrollIndicators(.hidden)
#if os(iOS)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    dragSelection.setVisibleFrame($0)
                }
                // Like a system menu, resting against an edge scrolls hidden rows in, one at a time.
                // Each step waits first, so a finger passing through the edge on its way in doesn't scroll.
                .task(id: dragSelection.scrollEdge) {
                    guard let edge = dragSelection.scrollEdge else { return }
                    while (try? await Task.sleep(for: .milliseconds(180))) != nil,
                          let id = dragSelection.scrollStep(toward: edge) {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                            proxy.scrollTo(id, anchor: edge == .top ? .top : .bottom)
                        }
                    }
                }
#endif
                .onChange(of: selection) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: isPresented) { _, presented in
                    if presented, let id = destinations.first?.id { proxy.scrollTo(id) }
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
#if os(iOS)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            dragSelection.setPanelFrame($0)
        }
#endif
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Cancel"), cancel)
        .accessibilityAction(.escape, cancel)
        .onChange(of: isInteractive, initial: true) { _, ready in
            titleIsAccessibilityFocused = ready
            dragSelection.setInteractive(ready)
        }
#if os(macOS)
        .onChange(of: isPresented, initial: true) { _, presented in
            if presented {
                selection = destinations.first?.id
                typedPrefix = ""
                lastTypedAt = .distantPast
            }
        }
        .background {
            Group {
                if isPresented {
                    SendPickerKeyboardInput(handle: handleKey)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                }
            }
            .transaction { $0.animation = nil; $0.disablesAnimations = true }
        }
#endif
    }

#if os(macOS)
    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 53:
            cancel()
        case 36, 76:
            if modifiers.contains(.command) { cancel() }
            else if isInteractive, let selection { choose(selection) }
        case 125:
            moveSelection(1)
        case 126:
            moveSelection(-1)
        case 51:
            if !typedPrefix.isEmpty { typedPrefix.removeLast() }
        case 48:
            moveSelection(modifiers.contains(.shift) ? -1 : 1)
        default:
            if modifiers.contains(.command) {
                return !Self.passthroughCommandKeys.contains(event.charactersIgnoringModifiers?.lowercased() ?? "")
            }
            guard !modifiers.contains(.control), !modifiers.contains(.option),
                  let characters = event.characters, !characters.isEmpty else { return true }
            if Date().timeIntervalSince(lastTypedAt) > 1 { typedPrefix = "" }
            typedPrefix += characters
            lastTypedAt = Date()
            if let match = destinations.first(where: {
                $0.displayName.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .hasPrefix(typedPrefix.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
            }) { selection = match.id }
        }
        return true
    }

    private func moveSelection(_ offset: Int) {
        let lists = destinations
        guard !lists.isEmpty else { return }
        let index = lists.firstIndex { $0.id == selection } ?? 0
        selection = lists[(index + offset + lists.count) % lists.count].id
    }
#endif
}

#if os(macOS)
private struct SendPickerKeyboardInput: NSViewRepresentable {
    let handle: (NSEvent) -> Bool

    func makeNSView(context: Context) -> SendPickerKeyboardView {
        SendPickerKeyboardView(handle: handle)
    }
    func updateNSView(_ view: SendPickerKeyboardView, context: Context) { view.handle = handle }
    static func dismantleNSView(_ view: SendPickerKeyboardView, coordinator: ()) { view.stop() }
}

private final class SendPickerKeyboardView: NSView {
    var handle: (NSEvent) -> Bool
    private var monitor: Any?

    init(handle: @escaping (NSEvent) -> Bool) {
        self.handle = handle
        super.init(frame: .zero)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.handle(event) ? nil : event
        }
    }
    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }
}
#endif
