import Foundation
import SnipSnapCore
import SwiftUI

extension ClipboardEntry {
    var clipboardTitle: String {
        let title = text
        if !title.isEmpty { return title }
        return standaloneImageRepresentations.isEmpty ? String(localized: "Clipboard item") : String(localized: "Image")
    }
}

/// Preserve view order among literal matches. Subsequence matches follow, with
/// shorter gaps first. Prepare highlights here so drawing a row never scans the text again.
struct ClipboardSearchResults: Sendable {
    let entries: [ClipboardEntry]
    let matches: [UUID: ClipboardMatch]
    let isPending: Bool

    private init() {
        entries = []
        matches = [:]
        isPending = true
    }

    static let pending = Self()

    @concurrent
    static func load(_ entries: [ClipboardEntry], query: String, options: ClipboardViewOptions,
                     extra: [UUID: String]) async -> Self {
        Self(options.apply(to: entries), query: query, extraText: { extra[$0.id] ?? "" })
    }

    init(_ entries: [ClipboardEntry], query: String, extraText: (ClipboardEntry) -> String = { _ in "" }) {
        isPending = false
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            self.entries = entries
            matches = [:]
            return
        }
        var exact: [ClipboardEntry] = []
        var fuzzy: [(entry: ClipboardEntry, cost: Int)] = []
        var highlights: [UUID: ClipboardMatch] = [:]
        let pattern = Array(needle.prefix(49))
        for entry in entries {
            if Task.isCancelled { break }
            let additional = extraText(entry)
            let match = ClipboardMatch(entry: entry, query: needle, additionalText: additional)
            if match.found {
                exact.append(entry)
                highlights[entry.id] = match
                continue
            }
            guard (3...48).contains(pattern.count) else { continue }
            let fields = [entry.text, entry.sourceApplication ?? "", additional] + entry.fileNames
            if let best = fields.compactMap({ Self.fuzzy(pattern, in: $0) }).min(by: { $0.cost < $1.cost }) {
                fuzzy.append((entry, best.cost))
                highlights[entry.id] = ClipboardMatch(entry: entry, excerpt: best.excerpt)
            }
        }
        self.entries = exact + fuzzy.sorted { $0.cost < $1.cost }.map(\.entry)
        matches = highlights
    }

    private static func fuzzy(_ pattern: [Character], in field: String) -> (cost: Int, excerpt: AttributedString)? {
        // Bound fuzzy work on long documents. Literal matching still searches the full payload.
        let text = String(field.prefix(2048))
        guard !text.isEmpty else { return nil }
        let limit = max(6, pattern.count * 2)
        var searchStart = text.startIndex
        var ranges: [Range<String.Index>] = []
        var gaps = 0
        while searchStart < text.endIndex {
            let next = pattern[ranges.count]
            guard let match = text.range(
                of: String(next), options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart..<text.endIndex, locale: .current
            ), !match.isEmpty else { return nil }
            if !ranges.isEmpty {
                gaps += text.distance(from: searchStart, to: match.lowerBound)
                if gaps > limit {
                    // This is the earliest possible occurrence of this pattern character.
                    // Skip starts too far away to reach it, including runs of repeated letters.
                    let earliest = text.index(match.lowerBound, offsetBy: -(limit + ranges.count),
                                              limitedBy: text.startIndex) ?? text.startIndex
                    searchStart = max(ranges[0].upperBound, earliest)
                    ranges.removeAll(keepingCapacity: true)
                    gaps = 0
                    continue
                }
            }
            ranges.append(match)
            searchStart = match.upperBound
            if ranges.count == pattern.count { break }
        }
        guard ranges.count == pattern.count, let start = ranges.first?.lowerBound else { return nil }
        var cursor = text[..<start].suffix(12).startIndex
        var summary = AttributedString()
        for range in ranges {
            summary += AttributedString(text[cursor..<range.lowerBound])
            var segment = AttributedString(text[range])
            segment.backgroundColor = SnipSnapColors.searchMatch
            segment.inlinePresentationIntent = .stronglyEmphasized
            summary += segment
            cursor = range.upperBound
        }
        summary += AttributedString(text[cursor...].prefix(28))
        return (gaps, summary)
    }
}

struct ClipboardMatch: Sendable {
    let content: SnipTextContent
    let excerpt: AttributedString?
    let found: Bool

    init(entry: ClipboardEntry, excerpt: AttributedString) {
        let title = entry.clipboardTitle
        if title.utf8.count <= SnipTextPreview.characterLimit, excerpt.characters.elementsEqual(title) {
            content = .prepared(source: title, text: excerpt, accessibilityText: title)
            self.excerpt = nil
        } else {
            content = .literal(title)
            self.excerpt = excerpt
        }
        found = true
    }

    init(entry: ClipboardEntry, query: String, additionalText: String = "") {
        let title = entry.clipboardTitle
        let fields = [entry.text] + entry.fileNames + [additionalText]
        for (index, field) in fields.enumerated() {
            guard !field.isEmpty, let range = field.localizedStandardRange(of: query) else { continue }
            found = true
            if index == 0, field.utf8.count <= SnipTextPreview.characterLimit,
               field[..<range.lowerBound].count < 55,
               !field[..<range.lowerBound].contains(where: \.isNewline) {
                content = .prepared(source: field, text: Self.highlight(field[...], range), accessibilityText: field)
                excerpt = nil
            } else {
                content = .literal(title)
                let context = field[..<range.lowerBound].suffix(18)
                let start = context.lastIndex(where: \.isNewline).map { field.index(after: $0) } ?? context.startIndex
                let end = field[range.upperBound...].prefix(44).endIndex
                excerpt = Self.highlight(field[start..<end], range)
            }
            return
        }
        content = .literal(title)
        excerpt = nil
        found = entry.sourceApplication?.localizedStandardContains(query) == true
    }

    private static func highlight(_ text: Substring, _ match: Range<String.Index>) -> AttributedString {
        var marked = AttributedString(text[match])
        marked.backgroundColor = SnipSnapColors.searchMatch
        marked.inlinePresentationIntent = .stronglyEmphasized
        return AttributedString(text[..<match.lowerBound]) + marked + AttributedString(text[match.upperBound...])
    }
}
