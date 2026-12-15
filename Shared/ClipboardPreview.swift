import ImageIO
import QuickLook
import SnipSnapCore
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

struct ClipboardPreviewContent: View {
    let entry: ClipboardEntry
    let files: [URL]
    var recognizedText: String = ""
    @State private var selectedFile: URL?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
                if !entry.plainText.isEmpty {
                    Text(verbatim: entry.plainText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                let images = entry.standaloneImageRepresentations
                ForEach(images.indices, id: \.self) { index in
                    ClipboardPreviewImage(data: images[index].data, number: index + 1)
                }
                if !recognizedText.isEmpty && recognizedText != entry.plainText {
                    Text("Text in Image").appFont(.headline)
                    Text(verbatim: recognizedText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                ForEach(files.indices, id: \.self) { index in
                    let file = files[index]
                    Button { selectedFile = file } label: {
                        Label(file.lastPathComponent, systemImage: "doc")
                    }
                    .accessibilityHint("Shows a preview of the file")
                }
                if files.isEmpty && !entry.fileURLs.isEmpty {
                    Label("Files are unavailable on this device.", systemImage: "doc.badge.ellipsis")
                }
                Divider()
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
#if os(macOS)
        .quickLookPreview($selectedFile, in: files)
#else
        .attachmentPreview($selectedFile, in: files)
#endif
        .accessibilityIdentifier("clipboard-preview-content")
    }
}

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
