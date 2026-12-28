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

/// Loads each saved snip's links once per device and keeps the results in the caches directory.
@MainActor
@Observable
final class LinkPreviewStore {
    /// Nil when the device couldn't reach the network, which says nothing about the page.
    typealias Loader = @MainActor (URL) async -> LinkPreview?

    private static let defaultsKey = "showsLinkPreviews"
    private static let concurrentLoads = 2

    private(set) var previews: [URL: LinkPreview] = [:]
    /// Turning this off also stops loading and deletes the previews on this device.
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.defaultsKey)
            if !isEnabled { clear() }
        }
    }

    @ObservationIgnored private let archive: LinkPreviewArchive
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let load: Loader
    @ObservationIgnored private var tasks: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private var clearing: Task<Void, Never>?
    @ObservationIgnored private var freeLoads = concurrentLoads
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    init(directory: URL, defaults: UserDefaults = .standard, load: @escaping Loader = LinkPreviewLoader.load) {
        archive = LinkPreviewArchive(directory: directory)
        self.defaults = defaults
        self.load = load
        isEnabled = defaults.object(forKey: Self.defaultsKey) as? Bool ?? true
        // The app may have quit before it finished deleting.
        if !isEnabled { clear() }
    }

    /// Nil in automated tests, so they never load a page.
    static func live() -> LinkPreviewStore? {
        let environment = ProcessInfo.processInfo.environment
        guard environment["XCTestConfigurationFilePath"] == nil, environment["SNIP_SNAP_UI_TESTING"] == nil else { return nil }
        return LinkPreviewStore(directory: URL.cachesDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "SnipSnap", directoryHint: .isDirectory)
            .appending(path: "LinkPreviews", directoryHint: .isDirectory))
    }

    func request(_ url: URL) {
        guard isEnabled, tasks[url] == nil, previews[url] ?? LinkPreview() == LinkPreview(),
              SnipLinks.allowsPreview(of: url) else { return }
        let clearing = clearing
        tasks[url] = Task {
            await clearing?.value
            await find(url)
            // Once this is cancelled, the entry belongs to a newer request.
            if !Task.isCancelled { tasks[url] = nil }
        }
    }

    private func find(_ url: URL) async {
        if let saved = await archive.preview(for: url) {
            if !Task.isCancelled, previews[url] != saved { previews[url] = saved }
            return
        }
        await startLoad()
        defer { endLoad() }
        guard !Task.isCancelled, let preview = await load(url), !Task.isCancelled else { return }
        previews[url] = preview
        await archive.save(preview, for: url)
    }

    private func startLoad() async {
        if freeLoads > 0 {
            freeLoads -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    private func endLoad() {
        if waiting.isEmpty {
            freeLoads += 1
        } else {
            waiting.removeFirst().resume()
        }
    }

    private func clear() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        previews = [:]
        let archive = archive
        clearing = Task { [clearing] in
            await clearing?.value
            await archive.removeAll()
        }
    }
}

extension EnvironmentValues {
    /// Nil shows links by site name and loads nothing, which is what tests get.
    @Entry var linkPreviews: LinkPreviewStore?
}

/// One file per link, named by a hash of its address.
actor LinkPreviewArchive {
    /// A page may have been down, so an empty result only counts this long.
    private static let emptyLifetime: TimeInterval = 24 * 60 * 60
    private let directory: URL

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
        // Previews were turned off, and `removeAll` may already have run. Link Presentation can take
        // seconds to stop, so deleting doesn't wait for it.
        guard !Task.isCancelled else { return }
        guard let data = try? JSONEncoder().encode(preview) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(for: url), options: .atomic)
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

enum LinkPreviewLoader {
    private static let timeout: TimeInterval = 15
    private static let iconPixels = 64
    private static let titleLength = 200

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    @MainActor
    static func load(_ url: URL) async -> LinkPreview? {
        // Cancelling is the one call made from elsewhere.
        nonisolated(unsafe) let provider = LPMetadataProvider()
        provider.timeout = timeout
        do {
            try Task.checkCancellation()
            let metadata = try await withTaskCancellationHandler {
                try await provider.startFetchingMetadata(for: url)
            } onCancel: {
                provider.cancel()
            }
            try Task.checkCancellation()
            let title = (try await youTubeTitle(of: url) ?? metadata.title).map(cleaned)
            var icon: Data?
            if let provider = metadata.iconProvider { icon = await iconData(from: provider) }
            return LinkPreview(title: title?.isEmpty == true ? nil : title, icon: icon)
        } catch {
            return isOffline(error) ? nil : LinkPreview()
        }
    }

    /// Link Presentation titles a YouTube video with its channel's name, so ask YouTube for the video's own.
    private static func youTubeTitle(of url: URL) async throws -> String? {
        guard let request = youTubeTitleRequest(for: url) else { return nil }
        let (data, response) = try await session.data(for: request)
        return try youTubeTitle(from: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Nil when YouTube has no title for the link. Throws when it may have one later, so the channel's name isn't kept.
    static func youTubeTitle(from data: Data, status: Int) throws -> String? {
        struct Video: Decodable { let title: String }
        if status == 429 || status >= 500 { throw URLError(.badServerResponse) }
        return status == 200 ? try? JSONDecoder().decode(Video.self, from: data).title : nil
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
