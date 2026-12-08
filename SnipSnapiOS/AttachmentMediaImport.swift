import CoreTransferable
import Foundation
import ImageIO
import PhotosUI
import SnipSnapCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum AttachmentSource {
    case files
    case photos
    case camera
}

struct AttachmentSourceMenu<Label: View>: View {
    let choose: (AttachmentSource) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu {
            Button("Choose Files", systemImage: "doc") { choose(.files) }
            Button("Choose Photos", systemImage: "photo.on.rectangle") { choose(.photos) }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Take Photo", systemImage: "camera") { choose(.camera) }
            }
        } label: {
            label()
        }
        .menuOrder(.fixed)
    }
}

struct AttachmentCameraPicker: UIViewControllerRepresentable {
    let onCapture: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture) }

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onCapture: (UIImage?) -> Void

        init(onCapture: @escaping (UIImage?) -> Void) {
            self.onCapture = onCapture
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            onCapture(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCapture(nil)
        }
    }
}

private final class TemporaryPhotoImport: @unchecked Sendable {
    let url: URL

    init(url: URL) { self.url = url }

    deinit {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

private struct PickedPhotoFile: Transferable, Sendable {
    let temporaryImport: TemporaryPhotoImport
    var url: URL { temporaryImport.url }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let values = try received.file.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            )
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw SnipLibraryError.attachmentCopyFailed
            }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("SnipSnapPhotoImports", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let source = CGImageSourceCreateWithURL(received.file as CFURL, nil),
                  CGImageSourceGetCount(source) > 0,
                  let type = CGImageSourceGetType(source),
                  let fileExtension = UTType(type as String)?.preferredFilenameExtension else {
                try? FileManager.default.removeItem(at: directory)
                throw SnipLibraryError.attachmentCopyFailed
            }
            let url = directory.appendingPathComponent("Photo.\(fileExtension)")
            do {
                try FileManager.default.copyItem(at: received.file, to: url)
                return PickedPhotoFile(temporaryImport: TemporaryPhotoImport(url: url))
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
    }
}

enum AttachmentMediaInput {
    case files([URL])
    case photos([PhotosPickerItem])
    case camera(UIImage)

    var itemCount: Int {
        switch self {
        case .files(let urls): urls.count
        case .photos(let items): items.count
        case .camera: 1
        }
    }
}

/// The attachments a staging pass is adding. The attachment strip shows one pending thumbnail for each
/// until the pass returns.
@MainActor @Observable
final class PendingAttachments {
    /// Each item's fraction complete, or nil while its source reports none. Photos loads report progress;
    /// copying files, encoding a camera photo, and pasting don't.
    private(set) var progress: [Double?]

    init(count: Int) {
        progress = Array(repeating: nil, count: count)
    }

    func report(_ fraction: Double?, forItemAt index: Int) {
        progress[index] = fraction
    }

    /// Follows a Foundation progress, such as a Photos load's, until the returned observation is invalidated.
    nonisolated func track(_ source: Progress, forItemAt index: Int) -> NSKeyValueObservation {
        source.observe(\.fractionCompleted, options: [.initial, .new]) { [self] source, _ in
            // The spinner stays until the load reports progress; an indeterminate progress reports 0.
            let fraction = source.fractionCompleted > 0 ? source.fractionCompleted : nil
            // The main queue keeps reports in order.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.report(fraction, forItemAt: index) }
            }
        }
    }
}

/// Stages picked media into a directory and reports each item's progress to its pending thumbnail.
typealias AttachmentMediaStage = @MainActor (
    AttachmentMediaInput, URL, PendingAttachments
) async throws -> [StagedAttachment]

enum AttachmentMediaStager {
    static func stage(
        _ input: AttachmentMediaInput, in root: URL, reportingTo pending: PendingAttachments
    ) async throws -> [StagedAttachment] {
#if DEBUG
        if ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_SLOW_STAGING"] == "1" {
            try await holdForUITest(pending, itemCount: input.itemCount)
        }
#endif
        return switch input {
        case .files(let urls): try await AttachmentDraftStager.stage(urls, in: root)
        case .photos(let items): try await stagePhotos(items, in: root, reportingTo: pending)
        case .camera(let image): [try await stageCameraImage(image, in: root)]
        }
    }

#if DEBUG
    /// Lets UI checks see pending thumbnails fill before the real staging runs.
    private static func holdForUITest(_ pending: PendingAttachments, itemCount: Int) async throws {
        for step in 1...10 {
            try await Task.sleep(for: .milliseconds(300))
            for index in 0..<itemCount {
                await pending.report(Double(step) / 10, forItemAt: index)
            }
        }
    }
#endif

    static func stagePhotos(
        _ items: [PhotosPickerItem], in root: URL, reportingTo pending: PendingAttachments
    ) async throws -> [StagedAttachment] {
        var imports: [PickedPhotoFile] = []
        defer { imports.removeAll() }
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let loaded = try await loadPhoto(item, reportingTo: pending, at: index)
            try Task.checkCancellation()
            guard let file = loaded else {
                throw SnipLibraryError.attachmentCopyFailed
            }
            imports.append(file)
        }
        return try await AttachmentDraftStager.stage(imports.map(\.url), in: root)
    }

    private static func loadPhoto(
        _ item: PhotosPickerItem, reportingTo pending: PendingAttachments, at index: Int
    ) async throws -> PickedPhotoFile? {
        var observation: NSKeyValueObservation?
        defer { observation?.invalidate() }
        return try await ProviderLoad<PickedPhotoFile?>.run { finish in
            let progress = item.loadTransferable(type: PickedPhotoFile.self) { result in
                finish { try result.get() }
            }
            observation = pending.track(progress, forItemAt: index)
            return progress
        }
    }

    static func stageCameraImage(_ image: UIImage, in root: URL) async throws -> StagedAttachment {
        let batchDirectory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = batchDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileName = "Photo.jpg"
        let url = directory.appendingPathComponent(fileName)
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let data = image.jpegData(compressionQuality: 0.9) else {
                throw SnipLibraryError.attachmentCopyFailed
            }
            try Task.checkCancellation()
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                try Task.checkCancellation()
                return StagedAttachment(fileName: fileName, byteCount: Int64(data.count), url: url)
            } catch {
                try? FileManager.default.removeItem(at: batchDirectory)
                throw error
            }
        }
        let staged = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else {
            try? FileManager.default.removeItem(at: batchDirectory)
            throw CancellationError()
        }
        return staged
    }
}

/// Scrolls the strip once to show its pending thumbnails, which may start past its edge.
struct RevealPendingAttachments: ViewModifier {
    let proxy: ScrollViewProxy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .id("pending-attachments")
            .onAppear {
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("pending-attachments") }
            }
    }
}

/// An attachment that's still being added: the strip's thumbnail shape with circular progress.
struct PendingAttachmentThumbnail: View {
    /// Nil shows indeterminate progress.
    let progress: Double?

    var body: some View {
        Rectangle()
            .fill(.quaternary)
            .overlay {
                if let progress {
                    PendingAttachmentProgressRing(progress: progress)
                } else {
                    ProgressView()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Adding Attachment")
            .accessibilityValue(progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "")
            .accessibilityAddTraits(.updatesFrequently)
    }
}

/// iOS draws a circular `ProgressView` as a spinner even with a value, so known progress fills a ring.
private struct PendingAttachmentProgressRing: View {
    let progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .stroke(.tertiary, lineWidth: 3)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 26, height: 26)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: progress)
    }
}
