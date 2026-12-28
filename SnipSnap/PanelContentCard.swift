import SwiftUI

private enum PanelContentCardMetrics {
    static let cornerRadius: CGFloat = 14
}

enum PanelCardLeadingMetrics {
    static let side: CGFloat = 24
    static let controlSide: CGFloat = 20
}

struct PanelLeadingChip<Content: View>: View {
    @Environment(\.self) private var environment
    private let appearance: SnipListAppearance?
    private let content: Content

    init(appearance: SnipListAppearance? = nil, @ViewBuilder content: () -> Content) {
        self.appearance = appearance
        self.content = content()
    }

    var body: some View {
        ZStack {
            shape.fill(appearance?.controlTint ?? SnipSnapTheme.compactActionFill)
            content.foregroundStyle(appearance.map { AnyShapeStyle($0.filledControlLabel(in: environment)) } ?? SnipSnapColors.textPrimary)
        }
        .frame(
            width: PanelCardLeadingMetrics.side,
            height: PanelCardLeadingMetrics.side
        )
        .contentShape(shape)
        .clipShape(shape)
    }

    private var shape: Circle {
        Circle()
    }
}

struct PanelCopyButton: View {
    let isCopied: Bool
    var isPinned = false
    var appearance: SnipListAppearance? = nil
    var label: PanelUseLabel? = nil
    let action: () -> Void

    private var title: String {
        if isCopied { return String(localized: "Copied") }
        if let label { return label.help }
        return isPinned ? String(localized: "Copy Pinned Snip") : String(localized: "Copy")
    }

    var body: some View {
        Button(action: action) {
            if isPinned, let appearance {
                Image(systemName: isCopied ? "checkmark.circle.fill" : "pin.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(appearance.controlTint)
                    .frame(width: PanelCardLeadingMetrics.side, height: PanelCardLeadingMetrics.side)
                    .contentShape(Circle())
            } else {
                PanelLeadingChip(appearance: appearance) {
                    Image(systemName: isCopied ? "checkmark" : (isPinned ? "pin.fill" : label?.systemImage ?? "doc.on.doc"))
                        .font(.system(size: 10, weight: .medium))
                        .symbolRenderingMode(.monochrome)
                }
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(title)
        .accessibilityLabel(isCopied ? String(localized: "Copied") : label?.title ?? title)
    }
}

struct PanelCommandNumberButton: View {
    let number: Int
    var isPinned = false
    var appearance: SnipListAppearance? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            PanelLeadingChip(appearance: appearance) {
                Text(String(number))
                    .font(AppTypography.font(size: 12, weight: .semibold).monospacedDigit())
            }
            .overlay(alignment: .bottomTrailing) {
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 7, weight: .semibold))
                        .padding(2)
                        .background(.background, in: Circle())
                        .offset(x: 3, y: 3)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPinned
            ? String(localized: "Copy Pinned Snip \(number)")
            : String(localized: "Copy \(number)"))
    }
}

struct PanelCopySlot: View {
    let isCopied: Bool
    var isPinned = false
    var appearance: SnipListAppearance? = nil
    var label: PanelUseLabel? = nil
    let commandNumber: Int?
    let copy: () -> Void
    let onPickCommandNumber: () -> Void

    var body: some View {
        if let commandNumber, !isCopied {
            PanelCommandNumberButton(
                number: commandNumber,
                isPinned: isPinned,
                appearance: appearance,
                action: onPickCommandNumber
            )
        } else {
            PanelCopyButton(isCopied: isCopied, isPinned: isPinned, appearance: appearance, label: label, action: copy)
        }
    }
}

struct PanelContentCardState: Equatable {
    var isSelected = false
    var isSubdued = false
}

enum PanelContentCardSurface {
    /// Raised off the panel: drag images, notices and a row being edited.
    case card
    /// Flat on the panel, with a fill only while selected.
    case row
}

struct PanelContentCard<Leading: View, Main: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let state: PanelContentCardState
    let surface: PanelContentCardSurface
    let alignment: VerticalAlignment
    private let hasLeading: Bool
    private let leading: Leading
    private let main: Main

    init(
        state: PanelContentCardState = .init(),
        surface: PanelContentCardSurface = .card,
        alignment: VerticalAlignment = .top,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder main: () -> Main
    ) {
        self.state = state
        self.surface = surface
        self.alignment = alignment
        hasLeading = true
        self.leading = leading()
        self.main = main()
    }

    var body: some View {
        HStack(alignment: alignment, spacing: SnipSnapSpacing.relatedContent) {
            if hasLeading {
                leading
                    .frame(
                        width: PanelCardLeadingMetrics.side,
                        height: PanelCardLeadingMetrics.side,
                        alignment: .center
                    )
            }

            main
                .frame(maxWidth: .infinity, alignment: .leading)

        }
        .padding(SnipSnapSpacing.cardContentInset)
        // A row's selection fill stays at full strength; it is the only sign of selection.
        .opacity(surface == .row ? subduedOpacity : 1)
        .background {
            switch surface {
            case .card: cardSurface
            case .row: if state.isSelected { rowSelection }
            }
        }
        .contentShape(shape)
        .opacity(surface == .card ? subduedOpacity : 1)
    }

    private var subduedOpacity: Double {
        state.isSubdued ? SnipSnapColors.doneCardOpacity : 1
    }

    private var cardSurface: some View {
        shape
            .fill(.regularMaterial)
            .overlay {
                if state.isSelected {
                    shape.fill(SnipSnapTheme.selectionFill)
                }
            }
            .overlay {
                shape.strokeBorder(
                    edge.color,
                    lineWidth: edge.width
                )
            }
            .shadow(
                color: SnipSnapColors.contentCardShadow(isSelected: state.isSelected),
                radius: state.isSelected ? 8 : 7,
                y: 3
            )
    }

    private var rowSelection: some View {
        shape
            .fill(SnipSnapTheme.selectionFill)
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(edge.color, lineWidth: edge.width)
                }
            }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(
            cornerRadius: PanelContentCardMetrics.cornerRadius,
            style: .continuous
        )
    }

    private var edge: PanelEdgeStyle {
        state.isSelected ? .selected : .content
    }
}

extension PanelContentCard where Leading == EmptyView {
    init(
        state: PanelContentCardState = .init(),
        alignment: VerticalAlignment = .top,
        @ViewBuilder main: () -> Main
    ) {
        self.state = state
        surface = .card
        self.alignment = alignment
        hasLeading = false
        leading = EmptyView()
        self.main = main()
    }
}
