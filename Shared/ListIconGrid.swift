import SnipSnapCore
import SwiftUI

struct ListIconGrid: View {
    private struct GridIcon: Identifiable {
        let categoryID: String
        let systemName: String
        var id: String { "\(categoryID):\(systemName)" }
    }

    @Binding var selection: String
    let query: String
    var inlineAccent: SnipListAppearance?
    var didSelect: () -> Void = {}
    @State private var recentIcons = SnipListIconOptions.recentIcons()

    private var cleanQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var browsing: Bool { cleanQuery.isEmpty }
    private var showsInitials: Bool {
        guard inlineAccent != nil else { return false }
        return browsing || [String(localized: "Use initials"), String(localized: "No icon"), "Aa"]
            .contains { $0.localizedCaseInsensitiveContains(cleanQuery) }
    }

#if os(macOS)
    private var usesContinuousGrid: Bool { showsInitials }
    private let alignment: HorizontalAlignment = .leading
    private let spacing: CGFloat = 8
    private let cellSize: CGFloat = 36
    private let headerInset: CGFloat = 10
    private var maximumWidth: CGFloat { inlineAccent == nil ? cellSize : .infinity }
#else
    private var usesContinuousGrid: Bool { inlineAccent != nil }
    private let alignment: HorizontalAlignment = .center
    private var spacing: CGFloat { inlineAccent == nil ? 12 : 8 }
    private let cellSize: CGFloat = 44
    private let headerInset: CGFloat = 8
    private let maximumWidth: CGFloat = .infinity
#endif

    var body: some View {
        let categories = SnipListIconOptions.displayedCategories(query: query, recentIcons: recentIcons)
        if categories.isEmpty && !showsInitials {
            ContentUnavailableView.search(text: query)
#if os(macOS)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
#endif
        } else {
#if os(macOS)
            ScrollView {
                if inlineAccent == nil && browsing {
                    SnipListNoIconButton(selection: $selection, didSelect: didSelect)
                        .padding([.horizontal, .top], 12)
                }
                grid(categories)
                    .padding(inlineAccent == nil
                        ? EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
                        : EdgeInsets(top: 4, leading: 2, bottom: SnipSnapSpacing.paneContentInset, trailing: 2))
            }
#else
            VStack(spacing: 8) {
                if inlineAccent == nil && browsing {
                    SnipListNoIconButton(selection: $selection, didSelect: didSelect)
                        .padding(.top, 8)
                }
                grid(categories)
                    .frame(maxWidth: .infinity)
                    .onAppear { recentIcons = SnipListIconOptions.recentIcons() }
            }
#endif
        }
    }

    private func grid(_ categories: [SnipListIconCategory]) -> some View {
        let column = GridItem(.adaptive(minimum: cellSize, maximum: maximumWidth), spacing: spacing)
        return LazyVGrid(columns: [column], alignment: alignment, spacing: spacing) {
            if usesContinuousGrid {
                if showsInitials { iconButton("") }
                ForEach(categories.flatMap(\.icons), id: \.self) { icon in
                    iconButton(icon)
                }
            } else {
                ForEach(categories) { category in
                    Section {
                        ForEach(category.icons.map {
                            GridIcon(categoryID: category.id, systemName: $0)
                        }) { icon in
                            iconButton(icon.systemName)
                        }
                    } header: {
                        Text(category.title)
                            .appFont(.caption, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, headerInset)
                    }
                }
            }
        }
    }

    private func iconButton(_ icon: String) -> some View {
        let selected = icon.isEmpty ? SnipList.icon(stored: selection) == nil : selection == icon
        let title = SnipListIconOptions.title(for: icon)
        return Button {
            selection = icon
#if os(macOS)
            // The Mac editor records only the final choice on save.
            guard inlineAccent == nil else { return }
#endif
            if !icon.isEmpty { SnipListIconOptions.recordRecentIcon(icon) }
            didSelect()
        } label: {
            symbol(icon, selected: selected)
                .frame(width: cellSize, height: cellSize)
                .background {
                    if selected { selectionBackground }
                }
#if os(iOS)
                .frame(maxWidth: .infinity, minHeight: cellSize)
#endif
                .contentShape(Rectangle())
        }
#if os(iOS)
        .buttonStyle(ListMarkButtonStyle())
#else
        .buttonStyle(.plain)
#endif
        .accessibilityLabel(icon.isEmpty ? String(localized: "Use initials") : title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(icon.isEmpty ? "list-icon-none" : "list-icon-\(icon)")
#if os(macOS)
        .accessibilityHint(icon.isEmpty ? Text("Shows the list’s first letters") : Text(""))
        .help(icon.isEmpty ? String(localized: "No icon — show the list’s first letters") : title)
#endif
    }

    @ViewBuilder private func symbol(_ icon: String, selected: Bool) -> some View {
#if os(iOS)
        if inlineAccent == nil {
            Image(systemName: icon)
                .appFont(.body, weight: .medium)
                .foregroundStyle(.primary)
        } else {
            SnipListMarkView(pickerIcon: icon, accent: selected ? inlineAccent : nil)
        }
#else
        SnipListMarkView(pickerIcon: icon, accent: selected ? inlineAccent : nil)
#endif
    }

    @ViewBuilder private var selectionBackground: some View {
#if os(macOS)
        if inlineAccent == nil {
            let edge = PanelEdgeStyle.selected
            RoundedRectangle(cornerRadius: 8)
                .fill(SnipSnapTheme.selectionFill)
                .stroke(edge.color, lineWidth: edge.width)
        } else {
            SnipListSelectionLens()
        }
#else
        SnipListSelectionLens()
#endif
    }
}

#if os(iOS)
struct ListMarkButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed && reduceMotion {
                    Circle().fill(.primary.opacity(0.12))
                }
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.9 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: configuration.isPressed)
    }
}
#endif
