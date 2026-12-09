import CoreGraphics
import ImageIO
@preconcurrency import QuickLookThumbnailing
import SnipSnapCore
import SwiftUI

struct AttachmentDraft: Equatable, Identifiable {
    enum Source: Equatable {
        case existing(attachmentID: UUID)
        case added
        case replacement(attachmentID: UUID)

        var originalAttachmentID: UUID? {
            switch self {
            case .existing(let attachmentID), .replacement(let attachmentID): attachmentID
            case .added: nil
            }
        }

        var isStaged: Bool {
            switch self {
            case .existing: false
            case .added, .replacement: true
            }
        }
    }

    let id: UUID
    let fileName: String
    let byteCount: Int64
    let url: URL?
    let source: Source
    var contentType: String? = nil

    static func added(_ file: StagedAttachment) -> AttachmentDraft {
        AttachmentDraft(
            id: UUID(),
            fileName: file.fileName,
            byteCount: file.byteCount,
            url: file.url,
            source: .added
        )
    }

    var libraryEdit: SnipAttachmentEdit? {
        switch source {
        case .existing(let attachmentID):
            .existing(attachmentID: attachmentID)
        case .added:
            url.map(SnipAttachmentEdit.added)
        case .replacement(let attachmentID):
            url.map { .replacement(attachmentID: attachmentID, sourceURL: $0) }
        }
    }

    @MainActor
    func previewURL(
        prepareExisting: (UUID) async -> URL?
    ) async -> URL? {
        switch source {
        case .existing(let attachmentID):
            await prepareExisting(attachmentID)
        case .added, .replacement:
            url
        }
    }

}

struct AttachmentEditorControls<Pending: View>: View {
    let attachments: [AttachmentDraft]
    let model: IOSAppModel
    let isDisabled: Bool
    /// The attachment `pending` stands in for while it's replaced. With none, `pending` follows the attachments.
    /// Each pending tile sets its own width.
    let pendingReplacementID: UUID?
    let preview: (AttachmentDraft) -> Void
    let replace: (AttachmentDraft, AttachmentSource) -> Void
    let remove: (AttachmentDraft) -> Void
    @ViewBuilder let pending: () -> Pending

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(attachments) { attachment in
                    if attachment.id == pendingReplacementID {
                        pending()
                    } else {
                        AttachmentEditorTile(
                            attachment: attachment,
                            model: model,
                            isDisabled: isDisabled,
                            preview: { preview(attachment) },
                            replace: { replace(attachment, $0) },
                            remove: { remove(attachment) }
                        )
                        .frame(width: 112)
                    }
                }
                if pendingReplacementID == nil {
                    pending()
                }
            }
        }
        .scrollIndicators(.hidden)
    }
}

private struct AttachmentEditorTile: View {
    let attachment: AttachmentDraft
    let model: IOSAppModel
    let isDisabled: Bool
    let preview: () -> Void
    let replace: (AttachmentSource) -> Void
    let remove: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let url = displayURL {
                AttachmentPreviewTile(
                    item: AttachmentPreviewItem(
                        id: attachment.id,
                        fileName: attachment.fileName,
                        byteCount: attachment.byteCount,
                        url: url
                    ),
                    action: preview
                )
                .disabled(isDisabled)
                .accessibilityIdentifier("attachment-row-\(attachment.fileName)")
            } else {
                Button(action: preview) {
                    ContentUnavailableView(
                        attachment.fileName,
                        systemImage: "icloud.and.arrow.down",
                        description: Text("Download and preview")
                    )
                    .aspectRatio(1, contentMode: .fit)
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .accessibilityIdentifier("download-attachment-\(attachment.fileName)")
            }

            HStack(spacing: 8) {
                AttachmentSourceMenu(choose: replace) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .disabled(isDisabled)
                .accessibilityLabel("Replace \(attachment.fileName)")
                .accessibilityIdentifier("replace-attachment-\(attachment.fileName)")
                Spacer()
                Button("Remove", systemImage: "trash", role: .destructive, action: remove)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .disabled(isDisabled)
                    .accessibilityLabel("Remove \(attachment.fileName)")
                    .accessibilityIdentifier("remove-attachment-\(attachment.fileName)")
            }
            .buttonStyle(.borderless)
        }
        .modifier(VisibleAttachmentPreparation(
            attachmentID: attachment.id,
            fileName: attachment.fileName,
            contentType: attachment.contentType,
            model: model,
            enabled: !attachment.source.isStaged
        ))
    }

    private var displayURL: URL? {
        if case .existing = attachment.source {
            return model.usableAttachmentURL(for: attachment.id)
        }
        return attachment.url
    }
}

/// An attachment the editor is still adding, at a finished tile's size so the strip grows once.
struct PendingAttachmentEditorTile: View {
    /// Nil shows indeterminate progress.
    let progress: Double?

    var body: some View {
        VStack(spacing: 8) {
            AttachmentTileCard(file: nil) {
                PendingAttachmentThumbnail(progress: progress)
                    .accessibilityIdentifier("edit-snip-pending-attachment")
            }
            // Holds the height of the finished tile's Replace and Remove row at any text size.
            HStack {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .frame(minWidth: 44, minHeight: 44)
                Spacer()
                Image(systemName: "trash")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .hidden()
        }
        .frame(width: 112)
    }
}

private struct AttachmentPreparationActivityKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var attachmentPreparationIsActive: Bool {
        get { self[AttachmentPreparationActivityKey.self] }
        set { self[AttachmentPreparationActivityKey.self] = newValue }
    }
}

struct VisibleAttachmentPreparation: ViewModifier {
    @Environment(\.attachmentPreparationIsActive) private var isActive

    private struct TaskIdentity: Hashable {
        let revision: UUID
        let isEnabled: Bool
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var preparationID = UUID()
    let attachmentID: UUID
    let fileName: String
    let contentType: String?
    let model: IOSAppModel
    var enabled = true

    private var shouldPrepare: Bool { enabled && isActive }

    func body(content: Content) -> some View {
        content
            .task(id: TaskIdentity(revision: preparationID, isEnabled: shouldPrepare)) {
                guard shouldPrepare,
                      AttachmentImageType.isImage(
                        fileName: fileName, contentType: contentType
                      ),
                      model.usableAttachmentURL(for: attachmentID) == nil,
                      model.attachmentTransferState(for: attachmentID) == .available else { return }
                _ = await model.prepareAttachment(
                    attachmentID, for: .preview, showsFailureAlert: false
                )
            }
            .onChange(of: model.attachmentTransferState(for: attachmentID)) { _, state in
                if shouldPrepare, state == .available { preparationID = UUID() }
            }
            .onChange(of: model.usableAttachmentURL(for: attachmentID)) { oldURL, newURL in
                if shouldPrepare, oldURL != nil && newURL == nil { preparationID = UUID() }
            }
            .onChange(of: scenePhase) { _, phase in
                if shouldPrepare, phase == .active { preparationID = UUID() }
            }
    }
}

struct StagedAttachment: Sendable {
    let fileName: String
    let byteCount: Int64
    let url: URL
}

enum AttachmentDraftLifecycle {
    static func allowsSaving(
        isSaving: Bool,
        isStaging: Bool,
        isImporting: Bool,
        isPickingMedia: Bool,
        isPreviewing: Bool
    ) -> Bool {
        !isSaving && !isStaging && !isImporting && !isPickingMedia && !isPreviewing
    }

}

enum AttachmentDraftStager {
    static func stage(_ urls: [URL], in root: URL) async throws -> [StagedAttachment] {
        let worker = Task.detached(priority: .userInitiated) {
            let fileManager = FileManager.default
            let batchDirectory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var staged: [StagedAttachment] = []
            do {
                for sourceURL in urls {
                    try Task.checkCancellation()
                    let didAccess = sourceURL.startAccessingSecurityScopedResource()
                    defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }
                    let sourceValues = try sourceURL.resourceValues(
                        forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
                    )
                    guard sourceValues.isRegularFile == true,
                        sourceValues.isSymbolicLink != true
                    else { throw SnipLibraryError.attachmentCopyFailed }

                    let fileName = sourceURL.lastPathComponent.isEmpty
                        ? "Attachment" : sourceURL.lastPathComponent
                    let directory = batchDirectory.appendingPathComponent(
                        UUID().uuidString,
                        isDirectory: true
                    )
                    let destination = directory.appendingPathComponent(fileName, isDirectory: false)
                    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                    try Task.checkCancellation()
                    try fileManager.copyItem(at: sourceURL, to: destination)
                    let values = try destination.resourceValues(
                        forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
                    )
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw SnipLibraryError.attachmentCopyFailed
                    }
                    staged.append(
                        StagedAttachment(
                            fileName: fileName,
                            byteCount: Int64(values.fileSize ?? 0),
                            url: destination
                        )
                    )
                }
                return staged
            } catch {
                clean(batchDirectory)
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    nonisolated static func clean(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
    }

    nonisolated static func clean(_ staged: [StagedAttachment]) {
        let batchDirectories = Set(staged.map {
            $0.url.deletingLastPathComponent().deletingLastPathComponent()
        })
        for directory in batchDirectories {
            clean(directory)
        }
    }
}

struct AttachmentPreviewItem: Identifiable {
    let id: UUID
    let fileName: String
    let byteCount: Int64
    let url: URL
}

struct AttachmentPreviewTile: View {
    let item: AttachmentPreviewItem
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            AttachmentTileCard(file: (item.fileName, item.byteCount)) {
                AttachmentThumbnail(url: item.url)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Preview \(item.fileName)")
        .accessibilityIdentifier("attachment-preview-\(item.fileName)")
    }
}

/// A square thumbnail over the file's name and size.
private struct AttachmentTileCard<Thumbnail: View>: View {
    /// Nil while the file is still being added: redacted labels hold a finished card's size.
    let file: (name: String, byteCount: Int64)?
    @ViewBuilder let thumbnail: () -> Thumbnail

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            thumbnail()
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))

            Group {
                // Fixed line counts keep a pending card at a finished card's height.
                Text(file?.name ?? "Adding\nAttachment")
                    .appFont(.body)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                    .lineLimit(2, reservesSpace: true)

                Text(ByteCountFormatter.string(fromByteCount: file?.byteCount ?? 0, countStyle: .file))
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .redacted(reason: file == nil ? .placeholder : [])
            .accessibilityHidden(file == nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct AttachmentThumbnail: View {
    @Environment(\.attachmentPreparationIsActive) private var isActive
    let url: URL
    @Environment(\.displayScale) private var displayScale
    @State private var image: Image?
    @State private var loadedURL: URL?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Rectangle()
                    .fill(.quaternary)
                if let displayedImage {
                    displayedImage
                        .resizable()
                        .scaledToFill()
                        .frame(
                            width: geometry.size.width,
                            height: geometry.size.height
                        )
                        .clipped()
                } else {
                    Image(systemName: "doc.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .task(id: isActive ? url : nil) {
            guard isActive else { return }
            await loadThumbnail()
        }
        .onChange(of: isActive) { _, active in
            if !active {
                image = nil
                loadedURL = nil
            }
        }
    }

    private var displayedImage: Image? {
        guard isActive else { return nil }
        if loadedURL == url, let image { return image }
        guard let cached = AttachmentThumbnailCache.shared.cachedImage(
            for: url,
            size: AttachmentThumbnailCache.tileSize,
            scale: displayScale
        ) else { return nil }
        return Image(decorative: cached, scale: displayScale, orientation: .up)
    }

    private func loadThumbnail() async {
        let requestedURL = url
        guard
            let thumbnail = await AttachmentThumbnailCache.shared.image(
                for: requestedURL,
                size: AttachmentThumbnailCache.tileSize,
                scale: displayScale
            ),
            !Task.isCancelled
        else { return }
        loadedURL = requestedURL
        image = Image(decorative: thumbnail, scale: displayScale, orientation: .up)
    }
}

struct ClipboardImageThumbnailID: Hashable, Sendable {
    private let entryID: UUID
    private let contentFingerprint: String
    private let representationIndex: Int

    init(entry: ClipboardEntry, representationIndex: Int) {
        entryID = entry.id
        contentFingerprint = entry.fingerprint
        self.representationIndex = representationIndex
    }

    func cacheKey(pixelLength: Int) -> String {
        "clipboard|\(entryID)|\(contentFingerprint)|image-\(representationIndex)|\(pixelLength)"
    }
}

struct ClipboardImageThumbnail: View {
    @Environment(\.attachmentPreparationIsActive) private var isActive
    let data: Data
    let id: ClipboardImageThumbnailID
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var loadedRequestID: RequestID?

    private struct RequestID: Hashable {
        let imageID: ClipboardImageThumbnailID
        let displayScale: CGFloat
    }

    private var requestID: RequestID { RequestID(imageID: id, displayScale: displayScale) }

    var body: some View {
        Group {
            if isActive, loadedRequestID == requestID, let image {
                Image(decorative: image, scale: displayScale, orientation: .up)
                    .resizable().scaledToFill()
            } else if isActive, let cached = AttachmentThumbnailCache.shared.cachedClipboardImage(
                id: id, size: CGSize(width: 64, height: 64), scale: displayScale
            ) {
                Image(decorative: cached, scale: displayScale, orientation: .up)
                    .resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: isActive ? requestID : nil) {
            guard isActive else { return }
            let requestedID = requestID
            let thumbnail = await AttachmentThumbnailCache.shared.clipboardImage(
                data: data, id: id, size: CGSize(width: 64, height: 64), scale: displayScale
            )
            guard !Task.isCancelled else { return }
            image = thumbnail
            loadedRequestID = requestedID
        }
        .onChange(of: isActive) { _, active in
            if !active {
                image = nil
                loadedRequestID = nil
            }
        }
    }
}

@MainActor
final class AttachmentThumbnailCache {
    static let tileSize = CGSize(width: 256, height: 256)
    static let shared = AttachmentThumbnailCache()

    private final class StoredImage: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private struct InFlight {
        let task: Task<CGImage?, Never>
        var waiters: Set<UUID>
    }

    private let images = NSCache<NSString, StoredImage>()
    private let resolvedKeys = NSCache<NSString, NSString>()
    private var inFlight: [String: InFlight] = [:]
    private let decode: @Sendable (URL, CGSize, CGFloat) async -> CGImage?

    init(decode: @escaping @Sendable (URL, CGSize, CGFloat) async -> CGImage? = decodeThumbnail) {
        images.countLimit = 180
        images.totalCostLimit = 96 * 1_024 * 1_024
        resolvedKeys.countLimit = 360
        self.decode = decode
    }

    func cachedImage(for url: URL, size: CGSize, scale: CGFloat) -> CGImage? {
        let lookup = Self.lookupKey(url: url, size: size, scale: scale)
        guard let key = resolvedKeys.object(forKey: lookup as NSString) else { return nil }
        return images.object(forKey: key)?.image
    }

    func image(for url: URL, size: CGSize, scale: CGFloat) async -> CGImage? {
        let lookup = Self.lookupKey(url: url, size: size, scale: scale)
        let key = await Task.detached(priority: .utility) {
            Self.versionedKey(url: url, size: size, scale: scale)
        }.value
        resolvedKeys.setObject(key as NSString, forKey: lookup as NSString)
        return await image(forKey: key) { [decode] in
            await decode(url, size, scale)
        }
    }

    func cachedClipboardImage(id: ClipboardImageThumbnailID, size: CGSize, scale: CGFloat) -> CGImage? {
        images.object(forKey: Self.clipboardKey(id: id, size: size, scale: scale) as NSString)?.image
    }

    func clipboardImage(data: Data, id: ClipboardImageThumbnailID, size: CGSize, scale: CGFloat) async -> CGImage? {
        await image(forKey: Self.clipboardKey(id: id, size: size, scale: scale)) {
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return Self.makeImageThumbnail(source: source, size: size, scale: scale)
        }
    }

    private nonisolated static func clipboardKey(id: ClipboardImageThumbnailID, size: CGSize, scale: CGFloat) -> String {
        id.cacheKey(pixelLength: pixelLength(size, scale: scale))
    }

    private func image(
        forKey key: String,
        decode: @escaping @Sendable () async -> CGImage?
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let image = images.object(forKey: key as NSString)?.image { return image }

        let waiterID = UUID()
        let task: Task<CGImage?, Never>
        if var request = inFlight[key] {
            request.waiters.insert(waiterID)
            inFlight[key] = request
            task = request.task
        } else {
            task = Task.detached(priority: .userInitiated) {
                await decode()
            }
            inFlight[key] = InFlight(task: task, waiters: [waiterID])
        }

        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseWaiter(waiterID, for: key)
            }
        }
        releaseWaiter(waiterID, for: key)
        guard !Task.isCancelled, let image else { return nil }
        images.setObject(
            StoredImage(image),
            forKey: key as NSString,
            cost: image.bytesPerRow * image.height
        )
        return image
    }

    private func releaseWaiter(_ waiterID: UUID, for key: String) {
        guard var request = inFlight[key], request.waiters.remove(waiterID) != nil else { return }
        if request.waiters.isEmpty {
            request.task.cancel()
            inFlight[key] = nil
        } else {
            inFlight[key] = request
        }
    }

    private nonisolated static func lookupKey(url: URL, size: CGSize, scale: CGFloat) -> String {
        "\(url.standardizedFileURL.path)|\(pixelLength(size, scale: scale))"
    }

    private nonisolated static func versionedKey(url: URL, size: CGSize, scale: CGFloat) -> String {
        var url = url
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [
            .fileResourceIdentifierKey,
            .contentModificationDateKey,
            .fileSizeKey,
        ])
        let identity = values?.fileResourceIdentifier.map(String.init(describing:))
            ?? url.standardizedFileURL.path
        let modified = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        let bytes = values?.fileSize ?? -1
        return "\(lookupKey(url: url, size: size, scale: scale))|\(identity)|\(modified)|\(bytes)"
    }

    private nonisolated static func pixelLength(_ size: CGSize, scale: CGFloat) -> Int {
        max(1, Int(ceil(max(size.width, size.height) * scale)))
    }

    private nonisolated static func decodeThumbnail(
        url: URL,
        size: CGSize,
        scale: CGFloat
    ) async -> CGImage? {
        if !Task.isCancelled,
           let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let thumbnail = makeImageThumbnail(source: source, size: size, scale: scale) {
            return thumbnail
        }
        guard !Task.isCancelled else { return nil }
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: size,
            scale: scale,
            representationTypes: [.thumbnail, .lowQualityThumbnail, .icon]
        )
        do {
            let representation = try await withTaskCancellationHandler {
                try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            } onCancel: {
                QLThumbnailGenerator.shared.cancel(request)
            }
            return representation.cgImage
        } catch {
            return nil
        }
    }

    private nonisolated static func makeImageThumbnail(
        source: CGImageSource,
        size: CGSize,
        scale: CGFloat
    ) -> CGImage? {
        let options: CFDictionary = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLength(size, scale: scale),
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
}
