import SwiftUI
import UIKit

/// How a library page shows its bar controls. The compact page stack sets it from the page's motion.
enum PageToolbarPresence {
    /// The controls work. Only the selected page has them once it settles.
    case interactive
    /// The page is sliding, so the controls show as their icons. UIKit rebuilds a menu's bar
    /// item on every frame its page moves, which would stall the swipe.
    case sliding
    /// An empty slot, for a page that isn't showing or while search covers the pages. The closed
    /// Duo gathers every page's controls into one column, so each page keeps its slots.
    case hidden
}

/// Icons of the controls a library page puts in its bar, shared with their sliding stand-ins.
enum PageToolbarSymbol {
    static let viewOptions = "line.3.horizontal.decrease"
    static let libraryActions = "ellipsis"
}

private struct PageToolbarPresenceKey: EnvironmentKey {
    static let defaultValue = PageToolbarPresence.interactive
}

extension EnvironmentValues {
    var pageToolbarPresence: PageToolbarPresence {
        get { self[PageToolbarPresenceKey.self] }
        set { self[PageToolbarPresenceKey.self] = newValue }
    }
}

struct CollectionScreenPresentation<TrailingControls: View, LibraryActions: View>: ViewModifier {
    @Environment(\.pageToolbarPresence) private var presence
    @Environment(\.prefersSideButtons) private var prefersSideButtons
    @ScaledMetric(relativeTo: .body) private var controlLength: CGFloat = 32
    let title: String
    var titleColor: Color = .primary
    var showsControls = true
    var recedesControls = false
    /// The view options menu.
    let trailingControls: TrailingControls
    let libraryActions: LibraryActions?

    private var controlTint: Color { recedesControls ? Color.secondary : SnipSnapTheme.controlTint }
    private var sharedBackground: Visibility { recedesControls || presence == .hidden ? .hidden : .automatic }

    // UIKit adopts menus as bar buttons, so hidden pages need an empty slot, not a hidden menu.
    @ViewBuilder
    private func controls<Controls: View>(_ controls: Controls, symbol: String) -> some View {
        switch presence {
        case .interactive:
            controls.tint(controlTint)
        case .sliding:
            // A button keeps the closed Duo's side placement, which a bare image loses.
            Button("", systemImage: symbol, action: {})
                .tint(controlTint)
                .accessibilityHidden(true)
        case .hidden:
            Color.clear
                .frame(width: controlLength, height: controlLength)
                .accessibilityHidden(true)
        }
    }

    @ToolbarContentBuilder
    private var trailingToolbarGroup: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            controls(trailingControls, symbol: PageToolbarSymbol.viewOptions)
            if let libraryActions {
                controls(libraryActions, symbol: PageToolbarSymbol.libraryActions)
            }
        }
        .sharedBackgroundVisibility(sharedBackground)
    }

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(title.isEmpty ? .inline : .large)
            .background {
                AppNavigationTitle(color: UIColor(titleColor))
                    .frame(width: 0, height: 0)
            }
            .toolbar {
                if showsControls {
                    if prefersSideButtons {
                        trailingToolbarGroup.sideButton()
                    } else {
                        trailingToolbarGroup
                    }
                }
            }
    }
}

/// Style this screen's native title while keeping its scroll and accessibility behavior.
private struct AppNavigationTitle: UIViewControllerRepresentable {
    let color: UIColor

    func makeUIViewController(context: Context) -> TitleController {
        TitleController()
    }

    func updateUIViewController(_ controller: TitleController, context: Context) {
        controller.titleColor = color
        controller.applyAppearance()
    }

    final class TitleController: UIViewController {
        var titleColor: UIColor = .label
        /// What the navigation item was last styled for. Styling copies three bar appearances and
        /// their fonts, and a page swipe updates every mounted page, so an unchanged update skips it.
        private var styledFor: StyleKey?

        private struct StyleKey: Equatable {
            let item: ObjectIdentifier
            let color: UIColor
            let sizeCategory: UIContentSizeCategory
            let legibilityWeight: UILegibilityWeight
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyAppearance()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyAppearance()
        }

        func applyAppearance() {
            guard let navigationController,
                  let item = navigationController.topViewController?.navigationItem else { return }
            let bar = navigationController.navigationBar
            // iPad drops the leading minimum margin for a column that starts inside the window, as
            // the page card beside the rail does, which would pin the large title to the card's edge.
            var margins = navigationController.view.directionalLayoutMargins
            if traitCollection.userInterfaceIdiom == .pad, margins.leading < margins.trailing {
                margins.leading = margins.trailing
                navigationController.view.directionalLayoutMargins = margins
            }
            // A color bridged from SwiftUI is a new object on every update, so compare what it resolves to.
            let key = StyleKey(
                item: ObjectIdentifier(item),
                color: titleColor.resolvedColor(with: traitCollection),
                sizeCategory: traitCollection.preferredContentSizeCategory,
                legibilityWeight: traitCollection.legibilityWeight
            )
            guard styledFor != key else { return }
            styledFor = key
            func styled(_ source: UINavigationBarAppearance) -> UINavigationBarAppearance {
                let appearance = source.copy() as! UINavigationBarAppearance
                appearance.titleTextAttributes[.font] = AppTypography.preferredFont(.headline, compatibleWith: traitCollection)
                appearance.largeTitleTextAttributes[.font] = AppTypography.preferredFont(.largeTitle, weight: .bold, compatibleWith: traitCollection)
                appearance.titleTextAttributes[.foregroundColor] = titleColor
                appearance.largeTitleTextAttributes[.foregroundColor] = titleColor
                return appearance
            }
            item.standardAppearance = styled(bar.standardAppearance)
            item.scrollEdgeAppearance = styled(bar.scrollEdgeAppearance ?? bar.standardAppearance)
            item.compactAppearance = styled(bar.compactAppearance ?? bar.standardAppearance)
        }
    }
}
