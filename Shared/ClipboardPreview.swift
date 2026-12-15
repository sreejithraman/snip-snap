import ImageIO
import QuickLook
import SnipSnapCore
import SnipSnapPersistence
import SwiftUI

extension ClipboardContentType {
    var title: String {
        switch self {
        case .all: String(localized: "All types")
        case .text: String(localized: "Text")
        case .links: String(localized: "Links")
        case .images: String(localized: "Images")
        case .files: String(localized: "Files")
        }
    }
}

struct ClipboardTypePicker: View {
    @Binding var selection: ClipboardContentType

    var body: some View {
        Picker("Content type", selection: $selection) {
            ForEach(ClipboardContentType.allCases, id: \.self) { type in
                Text(type.title).tag(type)
            }
        }
        .accessibilityIdentifier("clipboard-content-type")
    }
}

struct ClearClipboardTypeButton: View {
    @Binding var selection: ClipboardContentType

    var body: some View {
        Button { selection = .all } label: {
            Label(selection.title, systemImage: "xmark.circle.fill")
        }
        .help("Clear content type filter")
        .accessibilityLabel("Clear \(selection.title) filter")
        .accessibilityIdentifier("clear-clipboard-content-type")
    }
}

struct ClipboardPreviewFile: Sendable {
    let name: String
    let url: URL?

    @concurrent
    static func resolve(_ entry: ClipboardEntry, in store: ClipboardFileStore) async -> [Self] {
        func readable(_ url: URL?) -> URL? {
            guard let url, url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            return url
        }
        if entry.ownedFiles.isEmpty {
            return entry.fileURLs.map { Self(name: $0.lastPathComponent, url: readable($0)) }
        }
        return entry.ownedFiles.map { file in
            Self(name: file.name, url: readable(try? store.url(for: file)))
        }
    }
}

struct ClipboardPreviewContent: View {
    let entry: ClipboardEntry
    let fileStore: ClipboardFileStore
    let fileRevision: Int
    var recognizedText: String = ""
    @State private var files: [ClipboardPreviewFile] = []
    @State private var selectedFile: URL?

    var body: some View {
        Group {
            if entry.plainText.utf8.count > ClipboardPreviewText.inlineLimit,
               entry.fileURLs.isEmpty, entry.standaloneImageRepresentations.isEmpty {
                VStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
                    ClipboardPreviewText(text: entry.plainText)
                    Divider()
                    metadata
                }
                .padding()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
                        if !entry.plainText.isEmpty {
                            previewText(entry.plainText)
                        }
                        let images = entry.standaloneImageRepresentations
                        if !images.isEmpty {
                            LazyVStack(spacing: SnipSnapSpacing.paneContentInset) {
                                ForEach(images.indices, id: \.self) { index in
                                    ClipboardPreviewImage(data: images[index].data, number: index + 1)
                                }
                            }
                        }
                        if !recognizedText.isEmpty && recognizedText != entry.plainText {
                            Text("Text in Image").appFont(.headline)
                            previewText(recognizedText)
                        }
                        ForEach(files.indices, id: \.self) { index in
                            let file = files[index]
                            if let url = file.url {
                                Button { selectedFile = url } label: {
                                    Label(file.name, systemImage: "doc")
                                }
                                .accessibilityHint("Shows a preview of the file")
                            } else {
                                Label("\(file.name) is unavailable on this device.", systemImage: "doc.badge.ellipsis")
                            }
                        }
                        Divider()
                        metadata
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
            }
        }
        .task(id: fileRevision) {
            let resolved = await ClipboardPreviewFile.resolve(entry, in: fileStore)
            guard !Task.isCancelled else { return }
            files = resolved
        }
#if os(macOS)
        .quickLookPreview($selectedFile, in: files.compactMap(\.url))
#else
        .attachmentPreview($selectedFile, in: files.compactMap(\.url))
#endif
        .accessibilityIdentifier("clipboard-preview-content")
    }

    @ViewBuilder
    private func previewText(_ text: String) -> some View {
        if text.utf8.count <= ClipboardPreviewText.inlineLimit {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } else {
            ClipboardPreviewText(text: text).frame(height: 280)
        }
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent) {
            let source = [entry.sourceApplication, entry.sourceDeviceName]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            if !source.isEmpty { Text(verbatim: source).bold() }
            Text(entry.capturedAt.formatted(date: .abbreviated, time: .standard))
            Text(Int64(entry.retentionByteCount), format: .byteCount(style: .file))
        }
        .appFont(.caption)
        .foregroundStyle(.primary)
    }
}

/// TextKit lays out one paragraph at a time. Very long unbroken runs (e.g. minified
/// JSON) can stall either platform, so let the user step through them without truncation.
struct ClipboardPreviewText: View {
    static let inlineLimit = 4_096
    let text: String
    @State private var section = 0

    var body: some View {
        let sections = Self.sections(in: text)
        if sections.count == 1 {
            ClipboardTextDocument(text: text)
        } else {
            let current = min(section, sections.count - 1)
            VStack {
                HStack {
                    Picker("Preview section", selection: $section) {
                        ForEach(sections.indices, id: \.self) { index in
                            Text("Section \(index + 1) of \(sections.count)")
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .lineLimit(1)
                    .layoutPriority(1)
                    Spacer()
                    Button("Previous section", systemImage: "chevron.up") { section = current - 1 }
                        .disabled(current == 0)
                    Button("Next section", systemImage: "chevron.down") { section = current + 1 }
                        .disabled(current == sections.count - 1)
                }
                .labelStyle(.iconOnly)
#if os(iOS)
                .buttonStyle(.bordered)
                .controlSize(.large)
#endif
                ClipboardTextDocument(text: String(sections[current])).id(current)
            }
        }
    }

    static func sections(in text: String) -> [Substring] {
        let bytes = text.utf8
        var start = bytes.startIndex
        var sections: [Substring] = []
        var hasLongLine = false
        while var end = bytes.index(start, offsetBy: 65_536, limitedBy: bytes.endIndex) {
            if !hasLongLine, !bytes[start..<end].contains(0x0A) { hasLongLine = true }
            // Keep emoji, combining marks and CRLF pairs together.
            while String.Index(end, within: text) == nil { bytes.formIndex(after: &end) }
            sections.append(text[start..<end])
            start = end
        }
        guard hasLongLine else { return [text[...]] }
        if start < bytes.endIndex { sections.append(text[start...]) }
        return sections
    }
}

private struct ClipboardTextDocument {
    let text: String
}

#if os(macOS)
extension ClipboardTextDocument: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = false
            view.drawsBackground = false
            view.textContainerInset = .zero
            view.textContainer?.lineFragmentPadding = 0
            view.font = AppTypography.nativeFont(size: NSFont.preferredFont(forTextStyle: .body).pointSize)
            view.textColor = .labelColor
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let view = scroll.documentView as? NSTextView, view.string != text { view.string = text }
    }
}
#else
extension ClipboardTextDocument: UIViewRepresentable {
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.font = AppTypography.nativeFont(size: UIFont.preferredFont(forTextStyle: .body).pointSize)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}
#endif

private struct ClipboardPreviewImage: View {
    let data: Data
    let number: Int
    @State private var image: ClipboardImageDecoder.Preview?
    @State private var zoomed = false
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                VStack(alignment: .trailing) {
                    HStack {
                        Text("\(image.width) × \(image.height) pixels")
                            .appFont(.caption)
                        Spacer()
                        Button(zoomed ? "Fit Image" : "Zoom In",
                               systemImage: zoomed ? "minus.magnifyingglass" : "plus.magnifyingglass") {
                            zoomed.toggle()
                        }
                        .buttonStyle(.borderless)
                    }
                    Group {
                        if zoomed {
                            ScrollView([.horizontal, .vertical]) {
                                Image(decorative: image.bitmap, scale: 1).fixedSize()
                            }
                            .frame(height: 360)
                        } else {
                            Image(decorative: image.bitmap, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 420)
                        }
                    }
                    .accessibilityElement()
                    .accessibilityLabel("Clipboard image \(number)")
                }
            } else if failed {
                Label("Image unavailable", systemImage: "photo.badge.exclamationmark")
            } else {
                ProgressView("Loading image…")
            }
        }
        .task {
            guard image == nil, !failed else { return }
            let decoded = await ClipboardImageDecoder.image(data)
            guard !Task.isCancelled else { return }
            image = decoded
            failed = decoded == nil
        }
        .onDisappear { image = nil }
    }
}

enum ClipboardImageDecoder {
    struct Preview: Sendable {
        let bitmap: CGImage
        let width: Int
        let height: Int
    }

    @concurrent
    static func image(_ data: Data) async -> Preview? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rotated = (metadata?[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        return Preview(
            bitmap: image,
            width: metadata?[rotated ? kCGImagePropertyPixelHeight : kCGImagePropertyPixelWidth] as? Int ?? image.width,
            height: metadata?[rotated ? kCGImagePropertyPixelWidth : kCGImagePropertyPixelHeight] as? Int ?? image.height
        )
    }
}
