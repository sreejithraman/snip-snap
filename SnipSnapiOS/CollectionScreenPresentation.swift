import SnipSnapCloud
import SwiftUI
import UIKit

/// Which navigation bar a library page uses.
enum PageNavigationBar {
    /// The page has its own bar, with its title and controls.
    case own
    /// Compact pages slide under one bar, which stays still. Each page shows its title in its
    /// content, and the page stack puts the selected page's controls in the bar.
    case shared
}

/// Icons of the controls a library page puts in its bar.
enum PageToolbarSymbol {
    static let viewOptions = "line.3.horizontal.decrease"
    static let libraryActions = "ellipsis"
}

/// A page's view options and library actions, at the bar's trailing edge. While the list
/// editor is open they recede: secondary tint, no glass.
struct PageControlsGroup<ViewOptions: View, LibraryActions: View>: ToolbarContent {
    @Environment(\.libraryAccounts) private var accounts
    let recedes: Bool
    let viewOptions: ViewOptions
    let libraryActions: LibraryActions?

    private var tint: Color { recedes ? Color.secondary : SnipSnapTheme.controlTint }

    var body: some ToolbarContent {
        if accounts?.accounts.isEmpty == false {
            ToolbarItem(placement: .topBarLeading) {
                LibraryAccountMenu()
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            viewOptions.tint(tint)
            if let libraryActions {
                libraryActions.tint(tint)
            }
        }
        .sharedBackgroundVisibility(recedes ? .hidden : .automatic)
    }
}

extension EnvironmentValues {
    @Entry var pageNavigationBar = PageNavigationBar.own
}

struct CollectionScreenPresentation<TrailingControls: View, LibraryActions: View>: ViewModifier {
    @Environment(\.pageNavigationBar) private var navigationBar
    @Environment(\.prefersSideButtons) private var prefersSideButtons
    let title: String
    var titleColor: Color = .primary
    var showsControls = true
    var recedesControls = false
    /// The view options menu.
    let trailingControls: TrailingControls
    let libraryActions: LibraryActions?

    private var trailingToolbarGroup: some ToolbarContent {
        PageControlsGroup(
            recedes: recedesControls, viewOptions: trailingControls, libraryActions: libraryActions
        )
    }

    func body(content: Content) -> some View {
        // The page carries its own name, because a shared bar shows none. It's a label, because
        // the page's list keeps its own identifier.
        let page = content
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(title))
        switch navigationBar {
        case .own:
            ownBar(page)
        case .shared:
            page
        }
    }

    private func ownBar(_ content: some View) -> some View {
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

/// A compact page's title, the first row of its own list so it slides and scrolls with the page.
struct PageTitleRow: View {
    let title: String
    var color: Color = .primary
    var isHidden = false

    var body: some View {
        Text(title)
            .appFont(.largeTitle, weight: .bold)
            .foregroundStyle(color)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(isHidden ? 0 : 1)
            .accessibilityHidden(isHidden)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("page-title-\(title)")
            .background { PageListAnchor().accessibilityHidden(true) }
            .listRowSeparator(.hidden)
            .listRowInsets(.vertical, 0)
            .listRowBackground(Color.clear)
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
        /// their fonts, and the page updates with every library change, so an unchanged update skips it.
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
