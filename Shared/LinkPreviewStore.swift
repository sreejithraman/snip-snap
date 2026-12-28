import CryptoKit
import Foundation
import ImageIO
@preconcurrency import LinkPresentation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// What a page says about itself. Both are nil when the page offers nothing to show.
struct LinkPreview: Codable, Equatable, Sendable {
    var title: String?
    /// A small PNG.
    var icon: Data?
}

enum LinkPreviewResult: Equatable, Sendable {
    case loaded(LinkPreview)
    /// The page can't be previewed.
    case unavailable
    /// The device couldn't reach the network, so this says nothing about the page.
    case offline
}

/// Loads each saved snip's links once per device and keeps the results in the caches directory.
@MainActor
@Observable
final class LinkPreviewStore {
    typealias Loader = @MainActor (URL) async -> LinkPreviewResult

    static let defaultsKey = "showsLinkPreviews"
    private static let concurrentLoads = 2

    private(set) var previews: [URL: LinkPreview] = [:]
    /// Turning this off also deletes the previews on this device.
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.defaultsKey)
            guard !isEnabled else { return }
            previews = [:]
            waiting = []
            requested = []
            generation += 1
            let archive = archive
            clearing = Task { await archive.removeAll() }
        }
    }

    @ObservationIgnored private let archive: LinkPreviewArchive
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let load: Loader
    @ObservationIgnored private var requested: Set<URL> = []
    @ObservationIgnored private var waiting: [URL] = []
    @ObservationIgnored private var loadingCount = 0
    /// Marks loads that began before previews were turned off, so their results are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var clearing: Task<Void, Never>?

    init(directory: URL, defaults: UserDefaults = .standard, load: @escaping Loader = LinkPreviewLoader.load) {
        archive = LinkPreviewArchive(directory: directory)
        self.defaults = defaults
        self.load = load
        isEnabled = defaults.object(forKey: Self.defaultsKey) as? Bool ?? true
    }

    static func live() -> LinkPreviewStore? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return LinkPreviewStore(directory: caches
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "SnipSnap", isDirectory: true)
            .appendingPathComponent("LinkPreviews", isDirectory: true))
    }

    func request(_ url: URL) {
        guard isEnabled, SnipLinks.allowsPreview(of: url), requested.insert(url).inserted else { return }
        let generation = generation
        Task {
            await clearing?.value
            let saved = await archive.preview(for: url)
            guard generation == self.generation else { return }
            if let saved {
                previews[url] = saved
            } else {
                waiting.append(url)
                loadNext()
            }
        }
    }

    private func loadNext() {
        while loadingCount < Self.concurrentLoads, !waiting.isEmpty {
            let url = waiting.removeFirst()
            let generation = generation
            loadingCount += 1
            Task {
                await visit(url, generation: generation)
                loadingCount -= 1
                loadNext()
            }
        }
    }

    private func visit(_ url: URL, generation: Int) async {
        let result = await load(url)
        guard generation == self.generation else { return }
        switch result {
        case .loaded(let preview):
            previews[url] = preview
            await archive.save(preview, for: url)
        case .unavailable:
            // Saved too, so the site isn't asked again until the archive forgets it.
            previews[url] = LinkPreview()
            await archive.save(LinkPreview(), for: url)
        case .offline:
            requested.remove(url)
        }
        // Previews were turned off while this one was being written.
        if generation != self.generation { await archive.remove(url) }
    }
}

extension EnvironmentValues {
    /// Nil shows links by site name and loads nothing, which is what tests get.
    @Entry var linkPreviews: LinkPreviewStore?
}

/// One file per link, named by a hash of its address.
actor LinkPreviewArchive {
    private static let limit = 1_000
    /// A page may have been down, so an empty result only counts this long.
    static let emptyLifetime: TimeInterval = 24 * 60 * 60
    private let directory: URL
    private var hasPruned = false

    init(directory: URL) {
        self.directory = directory
    }

    private func file(for url: URL) -> URL {
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    func preview(for url: URL) -> LinkPreview? {
        let file = file(for: url)
        guard let data = try? Data(contentsOf: file),
              let preview = try? JSONDecoder().decode(LinkPreview.self, from: data) else { return nil }
        guard preview == LinkPreview() else { return preview }
        let saved = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        return Date().timeIntervalSince(saved ?? .distantPast) < Self.emptyLifetime ? preview : nil
    }

    func save(_ preview: LinkPreview, for url: URL) {
        guard let data = try? JSONEncoder().encode(preview) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(for: url), options: .atomic)
        prune()
    }

    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: file(for: url))
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Drops the oldest previews past the limit, once per launch.
    private func prune() {
        guard !hasPruned else { return }
        hasPruned = true
        let key = URLResourceKey.contentModificationDateKey
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key]),
              files.count > Self.limit else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [key]))?.contentModificationDate ?? .distantPast) }
        for (file, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - Self.limit) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

enum LinkPreviewLoader {
    private static let timeout: TimeInterval = 15
    private static let iconPixels = 64
    private static let titleLength = 200

    @MainActor
    static func load(_ url: URL) async -> LinkPreviewResult {
        let provider = LPMetadataProvider()
        provider.timeout = timeout
        do {
            let metadata = try await provider.startFetchingMetadata(for: url)
            let pageTitle = await youTubeTitle(of: url) ?? metadata.title
            let title = pageTitle.map(cleaned).flatMap { $0.isEmpty ? nil : $0 }
            var icon: Data?
            if let provider = metadata.iconProvider { icon = await iconData(from: provider) }
            return title == nil && icon == nil ? .unavailable : .loaded(LinkPreview(title: title, icon: icon))
        } catch {
            return isOffline(error) ? .offline : .unavailable
        }
    }

    /// Link Presentation titles a YouTube video with its channel's name, so ask YouTube for the video's own.
    private static func youTubeTitle(of url: URL) async -> String? {
        guard let request = youTubeTitleRequest(for: url),
              let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        struct Video: Decodable { let title: String }
        return try? JSONDecoder().decode(Video.self, from: data).title
    }

    static func youTubeTitleRequest(for url: URL) -> URLRequest? {
        guard let host = url.host()?.lowercased(),
              host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com"),
              let endpoint = URL(string: "https://www.youtube.com/oembed") else { return nil }
        let query = [URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "url", value: url.absoluteString)]
        return URLRequest(url: endpoint.appending(queryItems: query), timeoutInterval: timeout)
    }

    /// One line, because the title goes in a pill.
    static func cleaned(_ title: String) -> String {
        String(title.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(titleLength))
    }

    static func isOffline(_ error: any Error) -> Bool {
        var next: NSError? = error as NSError
        while let current = next {
            if current.domain == NSURLErrorDomain, [
                NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff, NSURLErrorCancelled,
            ].contains(current.code) { return true }
            if current.domain == LPErrorDomain,
               [LPError.metadataFetchTimedOut.rawValue, LPError.metadataFetchCancelled.rawValue].contains(current.code) { return true }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    @MainActor
    private static func iconData(from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: .image) { data, _ in
                continuation.resume(returning: data.flatMap(thumbnail))
            }
        }
    }

    nonisolated private static func thumbnail(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: iconPixels,
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
