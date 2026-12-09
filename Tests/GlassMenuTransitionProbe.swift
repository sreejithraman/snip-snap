import SwiftUI

// The glass menu transition probe both platforms' host tests drive.

@MainActor
final class GlassMenuTransitionProbe: ObservableObject {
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

struct GlassMenuTransitionContent: View {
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

struct TransitionTestFailure: Error, CustomStringConvertible {
    let description: String
}
