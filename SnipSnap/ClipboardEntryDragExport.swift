import AppKit
import SnipSnapCore
import UniformTypeIdentifiers

/// Builds the pasteboard items for dragging Clipboard entries to another app or a list tab.
///
/// The package copies each entry's stored forms rather than flattening them into
/// a Snip. Each stored clipboard item stays one drag item and keeps its place.
/// The first item also names the entries, so a list tab can add them.
struct ClipboardEntryDragExportPackage: PanelDragExportPackage {
    let entries: [ClipboardEntry]

    static let privateType = NSPasteboard.PasteboardType(UTType.snipSnapClipboardDrag.identifier)

    /// Within Snip Snap a list tab takes the entries as a move, which leaves the clipboard alone.
    static func sourceOperationMask(for context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .move] : .copy
    }

    func pasteboardWriters() -> [NSPasteboardWriting] {
        let items = entries.flatMap(Self.items(for:))
        if let first = items.first, let ids = try? JSONEncoder().encode(ClipboardDragPayload(ids: entries.map(\.id))) {
            first.setData(ids, forType: Self.privateType)
        }
        return items
    }

    private static func items(for entry: ClipboardEntry) -> [NSPasteboardItem] {
        let needsPlainTextFallback = !entry.items.contains { item in
            item.representations.contains { representation in
                representation.type == NSPasteboard.PasteboardType.string.rawValue
            }
        }
        return entry.items.enumerated().map { index, payload in
            let item = NSPasteboardItem()
            for representation in payload.representations {
                item.setData(
                    representation.data,
                    forType: NSPasteboard.PasteboardType(representation.type)
                )
            }
            if index == 0, needsPlainTextFallback, !entry.text.isEmpty {
                item.setString(entry.text, forType: .string)
            }
            return item
        }
    }
}
