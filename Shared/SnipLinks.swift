import Foundation

/// The web links in a snip's text.
enum SnipLinks {
    /// Far past any real snip's links, so a huge paste can't stall a row.
    private static let scannedLength = 20_000
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let prefixes = ["http://", "https://", "www."]

    private final class Entry: Sendable {
        let links: [URL]
        init(_ links: [URL]) { self.links = links }
    }

    /// NSCache is thread-safe, and rows ask for the same text on every redraw.
    nonisolated(unsafe) private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 500
        return cache
    }()

    /// Each link once, in reading order. A bare name such as `notes.md` isn't a link here,
    /// because many file names look like web addresses.
    static func links(in text: String) -> [URL] {
        var part = text.prefix(scannedLength)
        // A link cut off at the limit would lead somewhere else.
        if part.endIndex != text.endIndex { part = part[..<(part.lastIndex(where: \.isWhitespace) ?? part.startIndex)] }
        let scanned = String(part)
        guard prefixes.contains(where: { scanned.range(of: $0, options: .caseInsensitive) != nil }), let detector else { return [] }
        if let entry = cache.object(forKey: scanned as NSString) { return entry.links }
        var seen: Set<URL> = []
        let links = detector.matches(in: scanned, range: NSRange(scanned.startIndex..., in: scanned)).compactMap { match -> URL? in
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil,
                  let range = Range(match.range, in: scanned) else { return nil }
            let written = scanned[range].lowercased()
            guard prefixes.contains(where: written.hasPrefix), seen.insert(url).inserted else { return nil }
            return url
        }
        cache.setObject(Entry(links), forKey: scanned as NSString)
        return links
    }

    static func siteName(of url: URL) -> String {
        let host = url.host() ?? url.absoluteString
        return host.lowercased().hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static let privateSuffixes = ["localhost", "local", "internal", "intranet", "lan", "home", "corp", "test", "arpa"]
    private static let privateParameters = [
        "token", "code", "key", "sig", "secret", "password", "passcode", "pwd", "auth", "otp", "ticket", "session", "credential",
    ]

    /// Whether loading this page in the background is safe. Local addresses stay unvisited, and so do
    /// links that look like they sign someone in or work once, because loading one could use it up.
    static func allowsPreview(of url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user() == nil, url.password() == nil,
              let host = url.host(percentEncoded: false)?.lowercased(), host.contains("."), !host.contains(":"),
              let suffix = host.split(separator: ".").last.map(String.init),
              // Only a numeric address ends in a part that starts with a digit.
              !privateSuffixes.contains(suffix), suffix.first?.isNumber == false,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        // Some sign-in links keep their token after the "#", where the page's own script reads it.
        var fragment = URLComponents()
        fragment.query = components.fragment
        return !((components.queryItems ?? []) + (fragment.queryItems ?? [])).contains { item in
            // Matching too much only means the pill shows the site's name.
            item.value != nil && privateParameters.contains { item.name.localizedCaseInsensitiveContains($0) }
        }
    }
}
