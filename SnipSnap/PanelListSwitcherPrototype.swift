// PROTOTYPE: compares ways to switch lists in the Mac panel. Not for release.
// Pick one, then delete this file and the unused layouts in SnipListTabBarView.
import AppKit
import SwiftUI

enum PanelListSwitcherStyle: String, CaseIterable {
    case bar
    case rail
    case deck

    static let storageKey = "prototypeListSwitcher"

    /// Dev builds open on the rail. Release builds and tests keep the shipping bar.
    static var initial: Self {
#if DEBUG
        DevelopmentBuildIdentity.current == nil ? .bar : .rail
#else
        .bar
#endif
    }

    var name: String {
        switch self {
        case .bar: "Bar"
        case .rail: "Rail"
        case .deck: "Deck"
        }
    }

    /// Width the switcher takes beside the page, which the panel grows by.
    var extraPanelWidth: CGFloat {
        self == .rail ? PanelRailMetrics.width + SnipSnapSpacing.relatedContent : 0
    }
}

enum PanelRailMetrics {
    static let width: CGFloat = 40
    static let itemHeight: CGFloat = 40
    static let lensLength: CGFloat = 34
}

enum PanelDeckMetrics {
    static let cornerRadius = PanelShapeMetrics.paneCornerRadius
    static let sideInset: CGFloat = 3
    static let sheetGap: CGFloat = 2
    static let maximumStackHeight: CGFloat = 104
    static let maximumStripHeight: CGFloat = 26
    static let minimumStripHeight: CGFloat = 12
    static let minimumNamedStripHeight: CGFloat = 20

    static func stripHeight(count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return min(maximumStripHeight, max(minimumStripHeight, (maximumStackHeight / CGFloat(count)).rounded(.down)))
    }

    static let maximumStripCount = Int(maximumStackHeight / minimumStripHeight)
}

/// The part of a sheet that shows above the sheet in front of it. Its lower edge follows the front
/// sheet's rounded corners, so the two sheets of glass sit next to each other and never overlap.
struct PanelDeckStripShape: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = PanelDeckMetrics.cornerRadius
        let inset = PanelDeckMetrics.sideInset
        let bottom = rect.maxY - PanelDeckMetrics.sheetGap
        // Where the front sheet's corner arc, `inset` wider on each side, crosses this sheet's side.
        let reach = radius - inset
        let side = bottom + radius - (radius * radius - reach * reach).squareRoot()
        let angle = Angle(radians: acos(Double(reach / radius)))

        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: side))
        path.addLine(to: CGPoint(x: rect.minX, y: min(rect.minY + radius, side)))
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX + radius, y: rect.minY),
            radius: min(radius, side - rect.minY)
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.minY + radius),
            radius: min(radius, side - rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: side))
        path.addArc(
            center: CGPoint(x: rect.maxX - reach, y: bottom + radius), radius: radius,
            startAngle: -angle, endAngle: .degrees(-90), clockwise: true
        )
        path.addLine(to: CGPoint(x: rect.minX + reach, y: bottom))
        path.addArc(
            center: CGPoint(x: rect.minX + reach, y: bottom + radius), radius: radius,
            startAngle: .degrees(-90), endAngle: .degrees(-180) + angle, clockwise: true
        )
        path.closeSubpath()
        return path
    }
}

/// Glass behind the selected list. Solid when the system asks for less transparency or more contrast.
struct PanelListLens: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let color: Color

    var body: some View {
        if reduceTransparency || contrast == .increased {
            Circle()
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay { Circle().strokeBorder(color, lineWidth: PanelEdgeThickness.prominent) }
        } else {
            GlassEffectContainer {
                Color.clear.glassEffect(.regular.tint(color.opacity(0.28)), in: Circle())
            }
        }
    }
}

#if DEBUG
/// Sits in the empty gutter under the panel, clear of the interface being compared.
struct PanelListSwitcherPicker: View {
    @Binding var style: PanelListSwitcherStyle

    var body: some View {
        HStack(spacing: 2) {
            Text(verbatim: "PROTOTYPE")
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            ForEach(PanelListSwitcherStyle.allCases, id: \.self) { option in
                Button { style = option } label: {
                    Text(verbatim: option.name)
                        .padding(.horizontal, 8)
                        .frame(height: 16)
                        .background(
                            option == style ? Color.primary.opacity(0.18) : .clear, in: Capsule()
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(option == style ? .isSelected : [])
                .accessibilityIdentifier("prototype-switcher-\(option.rawValue)")
            }
        }
        .font(AppTypography.font(size: 10, weight: .semibold))
        .padding(.horizontal, 2)
        .frame(height: 20)
        .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
        .overlay { Capsule().strokeBorder(Color.primary.opacity(0.2), lineWidth: PanelEdgeThickness.subtle) }
    }
}

/// Grows or shrinks the panel by the switcher's width, keeping the page where it is on screen.
@MainActor
enum PanelListSwitcherWindow {
    private static let widthKey = "prototypeListSwitcherAppliedWidth"
    private static var appliedWidth: CGFloat?

    static func apply(_ style: PanelListSwitcherStyle, isRightToLeft: Bool) {
        guard let panel = NSApp.windows.lazy.compactMap({ $0 as? SnipSnapPanel }).first else { return }
        // A restored frame already includes the width from last time; a new default frame doesn't.
        let applied = appliedWidth
            ?? (panel.restoredSavedFrame ? CGFloat(UserDefaults.standard.double(forKey: widthKey)) : 0)
        let extra = style.extraPanelWidth
        appliedWidth = extra
        UserDefaults.standard.set(Double(extra), forKey: widthKey)

        panel.minSize.width = AppWindowDefaults.minimumSize.width + extra
        var frame = panel.frame
        let width = max(panel.minSize.width, frame.width + extra - applied)
        if !isRightToLeft { frame.origin.x -= width - frame.width }
        frame.size.width = width
        if let bounds = panel.screen?.visibleFrame {
            frame.origin.x = max(bounds.minX - AppWindowDefaults.effectGutter, frame.origin.x)
        }
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
    }
}
#endif
