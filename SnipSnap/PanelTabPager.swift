import SnipSnapCore
import SwiftUI

enum PanelTabPage: Hashable {
    case clipboard
    case list(UUID)

    var listID: UUID? {
        if case .list(let id) = self { id } else { nil }
    }

    static func ordered(lists: [SnipList]) -> [Self] {
        [.clipboard] + lists.map { .list($0.id) }
    }

    func adjacent(
        _ direction: PanelSwipeDirection,
        in pages: [Self],
        layoutDirection: LayoutDirection
    ) -> Self? {
        guard let index = pages.firstIndex(of: self) else { return nil }
        let step = (direction == .next ? 1 : -1)
            * (layoutDirection == .rightToLeft ? -1 : 1)
        let destination = index + step
        guard pages.indices.contains(destination) else { return nil }
        return pages[destination]
    }

    @MainActor
    func select(in model: AppModel) {
        switch self {
        case .clipboard:
            model.showClipboard()
        case .list(let listID):
            guard let list = model.lists.first(where: { $0.id == listID }) else { return }
            model.selectList(list)
        }
    }
}

/// Changes the page at once, as on iPad; only the rail's lens moves.
struct PanelTabPager<Page: View>: View {
    let selectedPage: PanelTabPage
    var onSelectionChange: () -> Void = {}
    @ViewBuilder let page: (PanelTabPage, Bool) -> Page

    /// Trails the selection by one update, so a departing page turns inactive before it goes.
    @State private var displayedPage: PanelTabPage?

    var body: some View {
        GeometryReader { geometry in
            let displayed = displayedPage ?? selectedPage
            page(displayed, displayed == selectedPage)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .allowsHitTesting(displayed == selectedPage)
                .disabled(displayed != selectedPage)
                .accessibilityHidden(displayed != selectedPage)
                .id(displayed)
                .transition(.identity)
        }
        .onAppear { displayedPage = selectedPage }
        .onChange(of: selectedPage) { _, target in
            onSelectionChange()
            displayedPage = target
        }
    }
}
