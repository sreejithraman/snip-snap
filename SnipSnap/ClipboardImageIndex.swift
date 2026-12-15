import Foundation
import SnipSnapCore
import Vision

/// Searchable text lives only as long as the corresponding image is in history.
@MainActor
final class ClipboardImageIndex {
    typealias Recognize = @Sendable (Data) async -> String

    private let recognize: Recognize
    private var textByPayload: [String: String] = [:]
    private var pending: [ClipboardEntry] = []
    private var activePayload: String?
    private var worker: Task<Void, Never>?
    var didUpdate: (() -> Void)?

    init(recognize: @escaping Recognize = recognizeText) {
        self.recognize = recognize
    }

    deinit { worker?.cancel() }

    func text(for entry: ClipboardEntry) -> String {
        textByPayload[entry.fingerprint] ?? ""
    }

    func update(_ entries: [ClipboardEntry]) {
        let images = entries.filter { !$0.standaloneImageRepresentations.isEmpty }
        let live = Set(images.map(\.fingerprint))
        textByPayload = textByPayload.filter { live.contains($0.key) }
        if let activePayload, !live.contains(activePayload) {
            worker?.cancel()
            worker = nil
            self.activePayload = nil
        }
        pending = images.filter { textByPayload[$0.fingerprint] == nil && activePayload != $0.fingerprint }
        startNextImage()
    }

    func waitForPendingImages() async {
        while let worker { await worker.value }
    }

    private func startNextImage() {
        guard worker == nil, !pending.isEmpty else { return }
        let entry = pending.removeFirst()
        let fingerprint = entry.fingerprint
        activePayload = fingerprint
        worker = Task(priority: .utility) { [weak self, recognize] in
            var lines: [String] = []
            for image in entry.standaloneImageRepresentations {
                guard !Task.isCancelled else { return }
                let text = await recognize(image.data)
                if !text.isEmpty { lines.append(text) }
            }
            guard !Task.isCancelled, let self else { return }
            textByPayload[fingerprint] = lines.joined(separator: "\n")
            activePayload = nil
            worker = nil
            startNextImage()
            didUpdate?()
        }
    }

    @concurrent
    static func recognizeText(in data: Data) async -> String {
        guard let image = await ClipboardImageDecoder.image(data), !Task.isCancelled else { return "" }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        guard let observations = try? await request.perform(on: image.bitmap), !Task.isCancelled else { return "" }
        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
