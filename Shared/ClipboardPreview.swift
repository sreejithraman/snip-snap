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
        ScrollView {
            LazyVStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
                if !entry.plainText.isEmpty {
                    ClipboardPreviewText(text: entry.plainText)
                }
                let images = entry.standaloneImageRepresentations
                ForEach(images.indices, id: \.self) { index in
                    ClipboardPreviewImage(data: images[index].data, number: index + 1)
                }
                if !recognizedText.isEmpty && recognizedText != entry.plainText {
                    Text("Text in Image").appFont(.headline)
                    ClipboardPreviewText(text: recognizedText)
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
}

struct ClipboardPreviewText: View {
    let text: String
    @State private var chunks: [Substring] = []
    nonisolated private static let chunkSize = 4_096

    var body: some View {
        if text.utf8.count <= Self.chunkSize {
            selectableText(text[...])
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                if chunks.isEmpty { ProgressView() }
                ForEach(chunks.indices, id: \.self) { index in
                    // The next Text already starts on its own line.
                    let chunk = chunks[index]
                    let wrapsAtNewline = index + 1 < chunks.count && chunk.last?.isNewline == true
                    selectableText(wrapsAtNewline ? chunk.dropLast() : chunk)
                }
            }
            .task(id: text) {
                let result = await Self.split(text)
                if !Task.isCancelled { chunks = result }
            }
        }
    }

    private func selectableText(_ content: Substring) -> some View {
        Text(verbatim: String(content))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    // Keep the full text available without laying out a multi-megabyte log in one Text view.
    @concurrent
    static func split(_ text: String) async -> [Substring] {
        var result: [Substring] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            guard !Task.isCancelled else { return [] }
            let prefix = remaining.prefix(chunkSize)
            var end = prefix.endIndex
            if end < remaining.endIndex, let newline = prefix.suffix(512).lastIndex(where: \.isNewline) {
                end = text.index(after: newline)
            }
            result.append(remaining[..<end])
            remaining = remaining[end...]
        }
        return result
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
