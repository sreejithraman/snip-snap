import SwiftUI
#if os(macOS)
import AppKit
import Carbon.HIToolbox
#else
import UIKit
#endif

private enum SnipLinkPillMetrics {
#if os(macOS)
    static let height: CGFloat = 24
#else
    static let height: CGFloat = 28
    /// The tap area is taller than the drawn pill.
    static let touchHeight: CGFloat = 44
#endif
    static let shownCount = 2
    static let maximumWidth: CGFloat = 220
    static let icon: CGFloat = 16
    static let listIcon: CGFloat = 28
    static let listWidth: CGFloat = 280
    static let listMaximumHeight: CGFloat = 360
}

/// A pill for each of the snip's first links, then one that lists them all. The row keeps one height for
/// any number of links and while previews load.
struct SnipLinkPills: View {
    let text: String
    @State private var showsAll = false
#if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
#endif

    var body: some View {
        let links = SnipLinks.links(in: text)
        if !links.isEmpty {
            let shown = links.prefix(SnipLinkPillMetrics.shownCount)
            HStack(spacing: 6) {
                ForEach(shown, id: \.self) { SnipLinkPill(url: $0) }
                if links.count > shown.count {
                    Button { showsAll = true } label: {
                        Text(verbatim: "+\(links.count - shown.count)")
                            .monospacedDigit()
                            .modifier(SnipLinkPillSurface())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel(Text("Show all \(links.count) links"))
                    .accessibilityIdentifier("snip-links-more")
#if os(macOS)
                    .focusable(false)
                    // Opens downward, clear of the snip it belongs to.
                    .popover(isPresented: $showsAll, arrowEdge: .bottom) {
                        SnipLinkList(links: links)
                            .background(EscapeCloser { showsAll = false })
                    }
#else
                    .popover(isPresented: $showsAll) { SnipLinkList(links: links) }
#endif
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
#if os(iOS)
            // Hides the tap area's extra height. At accessibility sizes the pill fills it.
            .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 0 : (SnipLinkPillMetrics.height - SnipLinkPillMetrics.touchHeight) / 2)
#endif
        }
    }
}

#if os(macOS)
/// The panel's text field keeps the keyboard while the list is open, so without this Escape would reach the
/// panel and hide it.
private struct EscapeCloser: NSViewRepresentable {
    let close: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.close = close }

    final class MonitorView: NSView {
        var close: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            monitor.map(NSEvent.removeMonitor)
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, closes(for: event) else { return event }
                close()
                return nil
            }
        }

        /// Only plain Escape, only in the list's window or the panel under it, and not while an input method uses it.
        private func closes(for event: NSEvent) -> Bool {
            guard let window, window.isVisible, let target = event.window, target === window || target === window.parent,
                  event.keyCode == UInt16(kVK_Escape),
                  event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return false }
            return (target.firstResponder as? NSTextView)?.hasMarkedText() != true
        }
    }
}
#endif

private struct SnipLinkPill: View {
    let url: URL

    var body: some View {
        CappedWidth(maximum: SnipLinkPillMetrics.maximumWidth) {
            SnipLinkButton(url: url) { preview in
                HStack(spacing: 5) {
                    SnipLinkIcon(data: preview?.icon, side: SnipLinkPillMetrics.icon)
                    Text(verbatim: preview?.title ?? SnipLinks.siteName(of: url)).lineLimit(1)
                }
                .modifier(SnipLinkPillSurface())
            }
        }
    }
}

/// Limits its content's width without growing to fill it, as `frame(maxWidth:)` would.
private struct CappedWidth: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: capped(proposal))
    }

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? maximum, maximum), height: proposal.height)
    }
}

private struct SnipLinkPillSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let edge = contrast == .increased ? 0.5 : colorScheme == .dark ? 0.16 : 0.1
        content
            .appFont(.caption, weight: .medium)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .frame(minHeight: SnipLinkPillMetrics.height)
            .background(.primary.opacity(colorScheme == .dark ? 0.12 : 0.06), in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(edge), lineWidth: 1) }
#if os(iOS)
            .frame(minHeight: SnipLinkPillMetrics.touchHeight)
#endif
            .contentShape(Rectangle())
    }
}

private struct SnipLinkList: View {
    let links: [URL]
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(links, id: \.self) { url in
                    SnipLinkButton(url: url) { preview in
                        HStack(spacing: 10) {
                            SnipLinkIcon(data: preview?.icon, side: SnipLinkPillMetrics.listIcon)
                            VStack(alignment: .leading, spacing: 1) {
                                if let title = preview?.title {
                                    Text(verbatim: title).appFont(.subheadline, weight: .medium)
                                    Text(verbatim: SnipLinks.siteName(of: url)).appFont(.caption).foregroundStyle(.secondary)
                                } else {
                                    // Links without a title often share a site, so show where each one goes.
                                    Text(verbatim: SnipLinks.siteName(of: url)).appFont(.subheadline, weight: .medium)
                                    let path = url.path(percentEncoded: false)
                                    if path.count > 1 {
                                        Text(verbatim: path).appFont(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                                    }
                                }
                            }
                            .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .contentShape(Rectangle())
                    }
                }
            }
            .padding(6)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: SnipLinkPillMetrics.listWidth, height: min(max(contentHeight, 1), SnipLinkPillMetrics.listMaximumHeight))
        .presentationCompactAdaptation(.popover)
        .accessibilityIdentifier("snip-links-list")
    }
}

/// Opens the link, and asks for its preview once it's on screen.
private struct SnipLinkButton<Label: View>: View {
    @Environment(\.linkPreviews) private var previews
    @Environment(\.openURL) private var openURL
    let url: URL
    @ViewBuilder let label: (LinkPreview?) -> Label

    var body: some View {
        let preview = previews?.previews[url]
        Button { openURL(url) } label: { label(preview) }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Open link: \(accessibilityTitle(preview))"))
            .accessibilityAddTraits(.isLink)
            .accessibilityIdentifier("snip-link")
            .task(id: previews?.isEnabled) { previews?.request(url) }
#if os(macOS)
            .help(Text(verbatim: url.absoluteString))
            .focusable(false)
#endif
    }

    private func accessibilityTitle(_ preview: LinkPreview?) -> String {
        let site = SnipLinks.siteName(of: url)
        return preview?.title.map { "\($0), \(site)" } ?? site
    }
}

private struct SnipLinkIcon: View {
    let data: Data?
    let side: CGFloat

    var body: some View {
        Group {
            if let image {
                image.resizable().scaledToFit()
            } else {
                Image(systemName: "globe")
                    .font(.system(size: side * 0.75))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side / 4, style: .continuous))
        .accessibilityHidden(true)
    }

    private var image: Image? {
#if os(macOS)
        data.flatMap(NSImage.init(data:)).map(Image.init(nsImage:))
#else
        data.flatMap(UIImage.init(data:)).map(Image.init(uiImage:))
#endif
    }
}

struct LinkPreviewSettingToggle<Label: View>: View {
    @Bindable var store: LinkPreviewStore
    @ViewBuilder let label: () -> Label

    var body: some View {
        Toggle(isOn: $store.isEnabled, label: label)
            .accessibilityIdentifier("link-previews-toggle")
    }
}

struct LinkPreviewSettingNote: View {
    var body: some View {
        Text("Snip Snap visits each link in your snips once to get its title and icon. The website can see that visit. Turning this off deletes saved previews.")
    }
}
