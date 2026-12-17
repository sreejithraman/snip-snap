import SnipSnapCloud
import SnipSnapCore
import SwiftUI

struct PanelHeaderView: View {
    static let searchPrompt = String(localized: "Search")
    static let clipboardFilterPrompt = String(localized: "Filter Clipboard")
    @Environment(\.libraryAccounts) private var accounts
    @ObservedObject var model: AppModel
    @ObservedObject var accessibilityPermissions: AccessibilityPermissionController
    @FocusState.Binding var focusedTarget: PanelFocusTarget?
    @Binding var showingViewOptions: Bool
    let closePanel: () -> Void
    let expandSearch: () -> Void
    let collapseSearch: () -> Void
    let reviewRecovery: () -> Void
    let moveSelectionToNewList: () -> Void
    let selectAllVisible: () -> Void
    let clipboardActions: ClipboardHistoryActions
    let syncedContentSettings: SyncedContentSettingsModel?
    let syncNow: (@MainActor () async -> Void)?

    private let searchControlInset: CGFloat = 8
    private let compactSearchWidth: CGFloat = 128
    private let minimumExpandedSearchWidth: CGFloat = 136
    private let minimumAccountMenuWidth: CGFloat = 64

    private var showsAccounts: Bool { accounts?.accounts.isEmpty == false }

    private var controlSpacing: CGFloat {
        let crowded = showsAccounts && filteringClipboard && model.needsAttentionCount > 0
        return crowded ? SnipSnapSpacing.relatedContent / 2 : SnipSnapSpacing.relatedContent
    }

    private var sideControlsWidth: CGFloat {
        let count = (model.isSearchExpanded ? 1 : 2)
            + (model.needsAttentionCount > 0 ? 1 : 0)
        return CGFloat(count) * PanelControlMetrics.floatingRowHeight
            + CGFloat(count - 1) * controlSpacing
    }

    var body: some View {
        HStack(spacing: controlSpacing) {
            Button(action: closePanel) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SnipSnapColors.textSecondary)
                    .panelStandaloneActionControl()
            }
            .buttonStyle(.plain)
            .help("Close panel")
            .accessibilityLabel("Close panel")
            .accessibilityIdentifier("panel-close")
            .frame(width: showsAccounts || filteringClipboard ? nil : sideControlsWidth, alignment: .leading)

            if showsAccounts {
                GeometryReader { space in
                    let menuWidth = max(
                        minimumAccountMenuWidth,
                        space.size.width - controlSpacing - minimumExpandedSearchWidth
                    )
                    HStack(spacing: controlSpacing) {
                        accountMenu(availableWidth: showsSearchField ? menuWidth : .infinity)
                        searchControl
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: PanelControlMetrics.floatingRowHeight)
            } else {
                searchControl
                    .frame(maxWidth: .infinity)
            }

            HStack(spacing: controlSpacing) {
                if model.needsAttentionCount > 0 {
                    needsAttentionButton
                }

                if !model.isSearchExpanded {
                    PanelViewOptionsButton(model: model, isPresented: $showingViewOptions)
                }

                PanelMoreButton(
                    model: model,
                    accessibilityPermissions: accessibilityPermissions,
                    focusedTarget: $focusedTarget,
                    moveSelectionToNewList: moveSelectionToNewList,
                    selectAllVisible: selectAllVisible,
                    clipboardActions: clipboardActions,
                    syncedContentSettings: syncedContentSettings,
                    syncNow: syncNow
                )
            }
            .frame(width: sideControlsWidth, alignment: .trailing)
        }
        .background { PanelDragRegion() }
    }

    private var filteringClipboard: Bool { model.isShowingClipboard && !model.isSearchExpanded }
    private var showsSearchField: Bool { model.isShowingClipboard || model.isSearchExpanded }

    private func accountMenu(availableWidth: CGFloat) -> some View {
        LibraryAccountMenu(availableWidth: availableWidth) { issue in
            model.presentError(
                issue.message, title: String(localized: "Couldn’t switch accounts"),
                operation: "account.switch"
            )
        }
    }

    private var searchControl: some View {
        HStack(spacing: 0) {
            if showsSearchField {
                Button {
                    if filteringClipboard { expandSearch() } else { focusedTarget = .search }
                } label: {
                    searchIcon.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.editingID != nil)
                .padding(.leading, controlSpacing)
                .help(filteringClipboard ? "Search all lists and Clipboard (⌘F)" : "Focus search")
                .accessibilityLabel(filteringClipboard ? "Search all lists and Clipboard" : "Focus search")
                .accessibilityIdentifier("global-search-expand")

                TextField(filteringClipboard ? Self.clipboardFilterPrompt : Self.searchPrompt,
                          text: filteringClipboard ? $model.clipboardFilter : $model.query)
                    .textFieldStyle(.plain)
                    .appFont(.body)
                    .foregroundStyle(SnipSnapColors.textPrimary)
                    .focused($focusedTarget, equals: filteringClipboard ? .clipboard : .search)
                    .disabled(model.editingID != nil || model.editingClipboardEntryID != nil)
                    .accessibilityLabel(filteringClipboard ? "Filter Clipboard" : "Search all lists and Clipboard")
                    .accessibilityIdentifier(filteringClipboard ? "clipboard-filter" : "global-search-field")
                    .id(filteringClipboard)

                if !filteringClipboard || !model.clipboardFilter.isEmpty {
                    Button {
                        if filteringClipboard {
                            model.clipboardFilter = ""
                            focusedTarget = .clipboard
                        } else {
                            collapseSearch()
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(SnipSnapColors.textSecondary)
                            .frame(
                                width: PanelControlMetrics.floatingRowHeight - searchControlInset,
                                height: PanelControlMetrics.floatingRowHeight
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.editingID != nil || model.editingClipboardEntryID != nil)
                    .padding(.trailing, searchControlInset)
                    .accessibilityLabel(filteringClipboard ? "Clear Clipboard filter" : "Close search")
                    .accessibilityIdentifier(filteringClipboard ? "clipboard-filter-clear" : "global-search-close")
                }
            } else {
                Button(action: expandSearch) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 0) {
                            searchIcon
                            Text("Search")
                        }
                        searchIcon
                    }
                    .foregroundStyle(SnipSnapColors.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: PanelControlMetrics.floatingRowHeight)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.editingID != nil)
                .help("Search all lists and Clipboard")
                .accessibilityLabel("Search all lists and Clipboard")
                .accessibilityIdentifier("global-search-expand")
            }
        }
        .frame(maxWidth: showsSearchField ? .infinity : compactSearchWidth)
        .frame(height: PanelControlMetrics.floatingRowHeight)
        .panelGlassSurface(
            in: Capsule(),
            interactive: true,
            tint: SnipSnapColors.nestedGlassTint
        )
    }

    private var searchIcon: some View {
        Image(systemName: "magnifyingglass")
            .foregroundStyle(SnipSnapColors.textSecondary)
            .frame(
                width: PanelControlMetrics.floatingRowHeight - searchControlInset,
                height: PanelControlMetrics.floatingRowHeight
            )
    }

    private var needsAttentionButton: some View {
        Button(action: reviewRecovery) {
            Image(systemName: "exclamationmark.circle.fill")
                .panelStandaloneActionControl()
        }
        .buttonStyle(.plain)
        .disabled(model.editingID != nil)
        .accessibilityLabel("Needs attention (\(model.needsAttentionCount))")
        .help("Needs attention (\(model.needsAttentionCount))")
    }
}
