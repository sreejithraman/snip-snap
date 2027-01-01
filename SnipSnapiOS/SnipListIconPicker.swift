import SnipSnapCore
import SwiftUI

struct SnipListIconPicker: View {
    @Binding var selection: String

    var body: some View {
        NavigationLink {
            SnipListIconBrowser(selection: $selection)
        } label: {
            Label {
                Text("Icon")
            } icon: {
                SnipListMarkView(mark: ListIconSymbol.pickerMark(for: selection), appearance: SnipListAppearance(preset: nil))
            }
        }
        .accessibilityIdentifier("choose-list-icon")
        .accessibilityLabel(
            "Choose list icon, current: \(SnipListIconOptions.title(for: selection))"
        )
    }
}

struct SnipListIconBrowser: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            ListIconSearchField(query: $query, usesGlassBackground: true)
                .padding(SnipSnapSpacing.paneContentInset)
            ScrollView {
                ListIconGrid(selection: $selection, query: query) { dismiss() }
                    .padding(SnipSnapSpacing.paneContentInset)
            }
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("list-icon-results")
        }
        .navigationTitle("Choose List Icon")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct InlineListIconPicker: View {
    @Binding var selection: String
    @Binding var query: String
    let accent: SnipListAppearance
    var searchFocus: FocusState<ListAppearanceField?>.Binding

    var body: some View {
        ScrollView { iconGrid }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("list-icon-results")
            .listEditorBar(edge: .top) { searchField }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private var searchField: some View {
        ListIconSearchField(query: $query, focus: searchFocus, usesGlassBackground: true)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, SnipSnapSpacing.paneContentInset)
            .padding(.bottom, SnipSnapSpacing.relatedContent)
    }

    private var iconGrid: some View {
        ListIconGrid(selection: $selection, query: query, inlineAccent: accent)
            .padding(.horizontal, SnipSnapSpacing.paneContentInset)
    }
}
