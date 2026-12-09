import Observation
import ImageIO
import SnipSnapCore
import SnipSnapCloud
import SnipSnapPersistence
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS

@MainActor
final class RecordingPasteboard: IOSPasteboardWriting {
    private(set) var writes: [[IOSCopyItem]] = []
    var succeeds = true
    var onNextWrite: (() -> Void)?

    func write(_ items: [IOSCopyItem]) -> Bool {
        writes.append(items)
        let onWrite = onNextWrite
        onNextWrite = nil
        onWrite?()
        return succeeds
    }
}

func testAttachment(
    id: UUID,
    fileName: String,
    byteCount: Int64 = 1
) throws -> SnipAttachment {
    let json = """
    {
      "id": "\(id.uuidString)",
      "fileName": "\(fileName)",
      "relativePath": "\(id.uuidString)/\(fileName)",
      "contentType": "public.text",
      "byteCount": \(byteCount)
    }
    """
    return try JSONDecoder().decode(SnipAttachment.self, from: Data(json.utf8))
}

func thumbnailTestImage(width: Int = 4, height: Int = 3) -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

/// Stands in for media staging and holds each pass until the test releases or fails it, as a slow
/// import would. A released pass stages its input for real.
@MainActor
final class HeldMediaStaging {
    private(set) var pending: PendingAttachments?
    private var gate: CheckedContinuation<Void, any Error>?

    var isHolding: Bool { gate != nil }

    func stage(
        _ input: AttachmentMediaInput, in root: URL, reportingTo pending: PendingAttachments
    ) async throws -> [StagedAttachment] {
        self.pending = pending
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { gate = $0 }
        } onCancel: {
            Task { @MainActor in self.open(.failure(CancellationError())) }
        }
        return try await AttachmentMediaStager.stage(input, in: root, reportingTo: pending)
    }

    func release() { open(.success(())) }

    func fail(_ error: any Error) { open(.failure(error)) }

    private func open(_ result: Result<Void, any Error>) {
        gate?.resume(with: result)
        gate = nil
    }
}

/// A pasted photo that loads only after `release()`, as a large copy would. `didStart` is fulfilled
/// when a paste begins loading it.
final class HeldPastedPhoto {
    let provider = NSItemProvider()
    let didStart = XCTestExpectation(description: "Held photo began loading")
    private let gate = DispatchSemaphore(value: 0)

    init(_ photo: URL) {
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all
        ) { [didStart, gate] completion in
            didStart.fulfill()
            DispatchQueue.global().async {
                gate.wait()
                completion(photo, false, nil)
            }
            return Progress(totalUnitCount: 1)
        }
    }

    func release() { gate.signal() }
}
