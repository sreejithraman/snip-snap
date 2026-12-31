import AppKit
import SnipSnapCore
import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum PanelControlMetrics {
    static let regularControlLength: CGFloat = 32
    static let floatingRowHeight = regularControlLength
    static let floatingIconLength: CGFloat = 18
    static let compactComposerHeight = regularControlLength
    static let compactControlLength = regularControlLength
    static let tabBarHeight: CGFloat = 40
    static let tabSelectionInset: CGFloat = 4
    static let compactSelectionWidth = tabBarHeight
    static let compactSelectionHeight = tabBarHeight - tabSelectionInset * 2
    static let actionIconLength: CGFloat = 12
    static let sendInset: CGFloat = 4
    static let actionHeight = compactComposerHeight - sendInset * 2
    static let actionWidth = actionHeight + actionIconLength
    static let inlineEntryInset: CGFloat = 4
    static let inlineEntryBaseHeight = compactComposerHeight + inlineEntryInset * 2
    static let inputVerticalPadding = SnipSnapSpacing.relatedContent

    static let tabItemWidth = compactSelectionWidth + tabSelectionInset * 2
}

enum PanelShapeMetrics {
    static let paneCornerRadius: CGFloat = 20
    static let listHeaderCornerRadius = paneCornerRadius
}

enum PanelDialogMetrics {
    static let clipboardContentWidth: CGFloat = 520
    static let width: CGFloat = 320
}

enum PanelListMetrics {
    static let horizontalContentInset = SnipSnapSpacing.paneContentInset
    static let rowSpacing = SnipSnapSpacing.relatedContent
    static let verticalContentInset: CGFloat = 12

    static let rowInsets = EdgeInsets(
        top: 0,
        leading: horizontalContentInset,
        bottom: 0,
        trailing: horizontalContentInset
    )

}

enum PanelComposerMetrics {
    /// Small glass barely blurs. Off the page, the composer sits on a material that blurs as much as
    /// the page does, with a light tint to keep its text clear over strong colors.
    static let separateGlassTint = Color(nsColor: .windowBackgroundColor).opacity(0.2)
    static let minimumTextLines = 1
    static let maximumTextLines = 5
    static let textLineRange = minimumTextLines...maximumTextLines
    static let textLineSpacing: CGFloat = 0
    static let maximumTextInputHeight = PanelTextInputLayout.maximumHeight(
        lineRange: textLineRange,
        lineSpacing: textLineSpacing
    )
    static let maximumTextRowHeight = maximumTextInputHeight
        + PanelControlMetrics.inputVerticalPadding * 2
    static let maximumAttachmentRowHeight = AttachmentPreviewMetrics.side
        + AttachmentPreviewMetrics.removeButtonOverflow * 2
        + PanelControlMetrics.inputVerticalPadding
    static let maximumInlineEntryHeight = maximumTextRowHeight
        + maximumAttachmentRowHeight
        + SnipSnapSpacing.relatedContent
        + PanelControlMetrics.inlineEntryInset * 2
}

enum PanelInlineEditMetrics {
    static let minimumTextLines = 2
    static let maximumTextLines = PanelComposerMetrics.maximumTextLines
    static let textLineRange = minimumTextLines...maximumTextLines
}

enum PanelOverlayLayout {
    static let listBaseBottomPadding: CGFloat = 10

    static func listBottomPadding(composerHeight: CGFloat) -> CGFloat {
        listBaseBottomPadding + max(composerHeight, 0)
    }
}

enum PanelGeometryChange {
    static let minimumMeaningfulChange: CGFloat = 0.5

    static func shouldApply(current: CGFloat, proposed: CGFloat) -> Bool {
        abs(current - proposed) >= minimumMeaningfulChange
    }
}

enum PanelComposerLayout {
    static func clampedEntryHeight(_ height: CGFloat) -> CGFloat {
        guard height.isFinite else { return PanelControlMetrics.inlineEntryBaseHeight }
        return min(max(height, 0), PanelComposerMetrics.maximumInlineEntryHeight)
    }
}

enum PanelComposerHeightCache {
    static func height(for listID: UUID, in heights: [UUID: CGFloat]) -> CGFloat {
        heights[listID] ?? PanelControlMetrics.inlineEntryBaseHeight
    }

    static func update(
        _ reportedHeight: CGFloat,
        for listID: UUID,
        in heights: inout [UUID: CGFloat]
    ) -> Bool {
        let height = PanelComposerLayout.clampedEntryHeight(reportedHeight)
        guard PanelGeometryChange.shouldApply(
            current: self.height(for: listID, in: heights),
            proposed: height
        ) else { return false }
        heights[listID] = height
        return true
    }
}

enum PinnedListHeaderSurface {
    static func isVisible(hasScrolledFromTop: Bool, headerMinY: CGFloat) -> Bool {
        hasScrolledFromTop
            && headerMinY <= PanelGeometryChange.minimumMeaningfulChange
    }
}

enum PanelListHeaderStyle {
    /// The page's own title: large in its list's color, compact once the page scrolls.
    case page(Color)
    /// One group among several, such as a list's matches in Search.
    case section
}

private enum PanelListHeaderMetrics {
    /// Stays the same while the title shrinks, so scrolling never shifts the rows.
    static let pageHeight: CGFloat = 48
    static let largeTitleSize = NSFont.preferredFont(forTextStyle: .title1).pointSize
    static let compactTitleSize = NSFont.preferredFont(forTextStyle: .headline).pointSize
}

/// Resizes and recolors one title in place; switching between two texts would crossfade them.
nonisolated private struct PanelListTitleStyle: ViewModifier, Animatable {
    /// 0 is the compact title, 1 the large one.
    var progress: CGFloat
    let compactSize: CGFloat
    let largeSize: CGFloat
    let largeColor: Color

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let size = compactSize + (largeSize - compactSize) * progress
        // Half points keep the shared font cache small.
        content
            .font(AppTypography.font(size: (size * 2).rounded() / 2, weight: .bold))
            .foregroundStyle(Color.primary.mix(with: largeColor, by: progress))
            // Otherwise each font change crossfades the old and new text.
            .contentTransition(.identity)
    }
}

struct PanelListHeader<Actions: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let style: PanelListHeaderStyle
    let hasScrolledFromTop: Bool
    let dragSessionController: PanelDragSessionController
    private let actions: Actions

    private var backgroundShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: PanelShapeMetrics.listHeaderCornerRadius,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: PanelShapeMetrics.listHeaderCornerRadius,
            style: .continuous
        )
    }

    init(
        _ title: String,
        style: PanelListHeaderStyle = .section,
        hasScrolledFromTop: Bool,
        dragSessionController: PanelDragSessionController,
        @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        self.style = style
        self.hasScrolledFromTop = hasScrolledFromTop
        self.dragSessionController = dragSessionController
        self.actions = actions()
    }

    var body: some View {
        let showsPinnedSurface = hasScrolledFromTop
        HStack(spacing: SnipSnapSpacing.relatedContent) {
            Text(title)
                .modifier(PanelListTitleStyle(
                    progress: isLarge ? 1 : 0,
                    compactSize: PanelListHeaderMetrics.compactTitleSize,
                    largeSize: PanelListHeaderMetrics.largeTitleSize,
                    largeColor: pageColor
                ))
                .lineLimit(1)
            Spacer(minLength: SnipSnapSpacing.relatedContent)
            actions
        }
        .buttonStyle(.borderless)
        .padding(
            .horizontal,
            PanelListMetrics.horizontalContentInset + SnipSnapSpacing.relatedContent
        )
        .frame(
            maxWidth: .infinity,
            minHeight: isLarge ? PanelListHeaderMetrics.pageHeight : PanelControlMetrics.floatingRowHeight,
            alignment: .leading
        )
        .background {
            backgroundShape
                .fill(.clear)
                .glassEffect(
                    .regular.tint(SnipSnapColors.nestedGlassTint),
                    in: backgroundShape
                )
                .visualEffect { content, proxy in
                    content.opacity(
                        PinnedListHeaderSurface.isVisible(
                            hasScrolledFromTop: showsPinnedSurface,
                            headerMinY: proxy.frame(
                                in: .scrollView(axis: .vertical)
                            ).minY
                        ) ? 1 : 0
                    )
                }
                .allowsHitTesting(false)
            PanelDragRegion()
            // Covers only the drawn bar: rows show in the space the compact title leaves.
            PanelDragBlockingRegion(controller: dragSessionController)
        }
        .frame(minHeight: reservedHeight, alignment: .top)
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: isLarge)
    }

    private var isLarge: Bool {
        if case .page = style { return !hasScrolledFromTop }
        return false
    }

    private var reservedHeight: CGFloat? {
        if case .page = style { return PanelListHeaderMetrics.pageHeight }
        return nil
    }

    private var pageColor: Color {
        if case .page(let color) = style { return color }
        return .primary
    }
}

extension PanelListHeader where Actions == EmptyView {
    init(
        _ title: String,
        style: PanelListHeaderStyle = .section,
        hasScrolledFromTop: Bool,
        dragSessionController: PanelDragSessionController
    ) {
        self.init(
            title, style: style, hasScrolledFromTop: hasScrolledFromTop,
            dragSessionController: dragSessionController
        ) { EmptyView() }
    }
}

enum PanelEdgeThickness {
    static let subtle: CGFloat = 0.5
    static let regular: CGFloat = 0.75
    static let strong: CGFloat = 1
    static let prominent: CGFloat = 1.5
}

struct PanelEdgeStyle: Equatable {
    let color: Color
    let width: CGFloat

    static let hidden = PanelEdgeStyle(color: .clear, width: 0)
    static let content = PanelEdgeStyle(
        color: SnipSnapColors.contentCardEdge,
        width: PanelEdgeThickness.regular
    )
    static let media = PanelEdgeStyle(
        color: SnipSnapColors.attachmentEdge,
        width: PanelEdgeThickness.regular
    )
    static let selected = PanelEdgeStyle(
        color: SnipSnapColors.selectionEdge,
        width: PanelEdgeThickness.strong
    )
    static let dropTarget = PanelEdgeStyle(
        color: SnipSnapColors.dropTargetEdge,
        width: PanelEdgeThickness.prominent
    )
}

extension View {
    func panelStandaloneActionControl(
        length: CGFloat = PanelControlMetrics.compactControlLength,
        isSeparateComposer: Bool = false
    ) -> some View {
        let shape = Circle()
        return frame(
            width: length,
            height: length
        )
        .panelGlassSurface(
            in: shape,
            interactive: true,
            tint: isSeparateComposer ? PanelComposerMetrics.separateGlassTint : SnipSnapColors.nestedGlassTint
        )
        .background { if isSeparateComposer { shape.fill(.ultraThinMaterial) } }
        .contentShape(shape)
    }

    func panelEmbeddedInputSurface(
        minHeight: CGFloat = PanelControlMetrics.floatingRowHeight,
        isSeparateComposer: Bool = false
    ) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: minHeight / 2,
            style: .continuous
        )
        return frame(minHeight: minHeight)
            .background {
                GlassEffectContainer {
                    Color.clear
                        .panelGlassSurface(
                            in: shape, interactive: true,
                            tint: isSeparateComposer ? PanelComposerMetrics.separateGlassTint : nil
                        )
                        .background { if isSeparateComposer { shape.fill(.ultraThinMaterial) } }
                }
            }
            .contentShape(shape)
    }

    func panelGlassSurface<S: InsettableShape>(
        in shape: S,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        let glass = Glass.regular.tint(tint)
        return glassEffect(interactive ? glass.interactive() : glass, in: shape)
    }

    func panelDropTargetState<S: InsettableShape>(
        in shape: S,
        isTargeted: Bool
    ) -> some View {
        overlay {
            if isTargeted {
                let edge = PanelEdgeStyle.dropTarget
                shape
                    .fill(SnipSnapColors.dropTargetFill)
                    .overlay {
                        shape.strokeBorder(
                            edge.color,
                            lineWidth: edge.width
                        )
                    }
                    .allowsHitTesting(false)
            }
        }
    }

    func panelCompactStateSurface(
        isEmphasized: Bool,
        isSubdued: Bool = false,
        tint: Color? = nil
    ) -> some View {
        background {
            Capsule(style: .continuous)
                .fill(
                    isEmphasized
                        ? (tint?.opacity(0.18) ?? SnipSnapTheme.compactSelectionFill)
                        : isSubdued
                            ? SnipSnapColors.compactSubduedFill
                            : .clear
                )
        }
    }

    func panelBlankDragOverlay() -> some View {
        modifier(PanelBlankDragOverlay())
    }

}

struct PanelDragRegion: View {
    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents()
            .accessibilityHidden(true)
    }
}

private struct PanelBlankDragOverlay: ViewModifier {
    @State private var blankHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                PanelBlankDragRegion.height(
                    viewportHeight: geometry.containerSize.height,
                    contentHeight: geometry.contentSize.height
                )
            } action: { _, height in
                guard PanelGeometryChange.shouldApply(current: blankHeight, proposed: height) else { return }
                blankHeight = height
            }
            .overlay(alignment: .bottom) {
                PanelBlankDragRegion(blankHeight: blankHeight)
            }
    }
}

struct PanelBlankDragRegion: View {
    let blankHeight: CGFloat

    static func height(viewportHeight: CGFloat, contentHeight: CGFloat) -> CGFloat {
        guard viewportHeight > 0, contentHeight > 0 else { return 0 }
        return max(viewportHeight - contentHeight, 0)
    }

    var body: some View {
        if blankHeight > 0 {
            PanelDragRegion()
                .frame(maxWidth: .infinity)
                .frame(height: blankHeight)
        }
    }
}

/// Cancel and Save for an inline edit, the same for snips and Clipboard entries.
struct PanelInlineEditCommitButtons: View {
    let saveTitle: String
    let canSave: Bool
    let tint: Color
    let labelColor: Color
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        Button(action: cancel) {
            Image(systemName: "xmark")
                .font(.system(size: PanelControlMetrics.actionIconLength, weight: .semibold))
                .foregroundStyle(.secondary)
                .panelStandaloneActionControl(length: PanelControlMetrics.actionHeight)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("Cancel Editing")
        .accessibilityLabel("Cancel Editing")

        PanelGlassActionButton(
            systemImage: "checkmark", isEnabled: canSave, tint: tint, labelColor: labelColor, action: save
        )
        .keyboardShortcut("s", modifiers: .command)
        .help(saveTitle)
        .accessibilityLabel(saveTitle)
    }
}

struct PanelGlassActionButton: View {
    let systemImage: String
    let isEnabled: Bool
    let tint: Color
    let labelColor: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(PanelGlassActionButtonStyle(tint: tint, labelColor: labelColor))
        .disabled(!isEnabled)
    }
}

private struct PanelGlassActionButtonStyle: ButtonStyle {
    let tint: Color
    let labelColor: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: PanelControlMetrics.actionIconLength, weight: .semibold))
            .foregroundStyle(
                isEnabled
                    ? labelColor
                    : SnipSnapColors.idleActionLabel
            )
            .frame(
                width: PanelControlMetrics.actionWidth,
                height: PanelControlMetrics.actionHeight
            )
            .panelGlassSurface(
                in: Capsule(),
                interactive: isEnabled,
                tint: isEnabled
                    ? tint
                    : SnipSnapColors.idleActionGlassTint
            )
            .contentShape(Capsule())
    }
}
