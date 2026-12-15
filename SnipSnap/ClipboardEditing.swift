import Foundation
import SnipSnapCore
import SnipSnapPersistence

extension ClipboardEntry {
    var canEditClipboardText: Bool {
        supportsPlainText && items.count == 1 && ownedFiles.isEmpty
            && items[0].representations.allSatisfy {
                ["public.utf8-plain-text", "public.plain-text", "public.rtf", "public.html"].contains($0.type)
            }
    }

    var hasFormatting: Bool {
        items.contains { item in
            item.representations.contains { $0.type == "public.rtf" || $0.type == "public.html" }
        }
    }

    static func textPayload(_ text: String) -> ClipboardPayloadItem {
        .init(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])
    }
}

enum ClipboardEditError: Error, Equatable {
    case changed
    case duplicate
    case invalidText
    case limit
}

extension ClipboardHistoryStore {
    /// Check the latest payload and save in one store operation, preserving pin and sync metadata.
    func editText(of original: ClipboardEntry, to text: String) throws -> ClipboardHistoryState {
        var state = try load()
        guard var entry = state.entries.first(where: { $0.id == original.id }),
              entry.hasSamePayload(as: original), entry.canEditClipboardText else { throw ClipboardEditError.changed }
        guard !text.isEmpty, text.utf8.count <= ClipboardHistoryState.representationByteLimit else {
            throw ClipboardEditError.invalidText
        }
        guard entry.plainText != text else { return state }
        entry.items = [ClipboardEntry.textPayload(text)]
        entry.plainText = text
        entry.payloadFingerprint = nil
        entry.modifiedAt = max(Date(), entry.modifiedAt.addingTimeInterval(0.000001))
        guard !state.entries.contains(where: { $0.id != entry.id && $0.hasSamePayload(as: entry) }) else {
            throw ClipboardEditError.duplicate
        }
        let count = state.entries.count
        state.replace(entry)
        guard state.entries.count == count else { throw ClipboardEditError.limit }
        try save(state)
        return state
    }
}
