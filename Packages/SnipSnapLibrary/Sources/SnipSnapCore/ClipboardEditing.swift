import CryptoKit
import Foundation

public extension ClipboardEntry {
    /// RTFD can contain embedded attachments even when the extracted text looks ordinary.
    var containsOnlyText: Bool {
        !plainText.isEmpty && ownedFiles.isEmpty && !items.isEmpty && items.allSatisfy { item in
            !item.representations.isEmpty && item.representations.allSatisfy {
                ["public.utf8-plain-text", "public.plain-text", "public.rtf", "public.html"].contains($0.type)
            }
        }
    }

    var canEditClipboardText: Bool { items.count == 1 && containsOnlyText }

    var hasFormatting: Bool {
        items.contains { item in
            item.representations.contains { $0.type == "public.rtf" || $0.type == "public.html" }
        }
    }

    static func textPayload(_ text: String) -> ClipboardPayloadItem {
        .init(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])
    }
}

public enum ClipboardEditError: Error, Equatable {
    case changed
    case duplicate
    case invalidText
    case limit
}

public extension ClipboardHistoryState {
    mutating func editText(of original: ClipboardEntry, to text: String, at date: Date = Date()) throws {
        guard var entry = entries.first(where: { $0.id == original.id }),
              entry.hasSamePayload(as: original), entry.canEditClipboardText else { throw ClipboardEditError.changed }
        guard !text.isEmpty, text.utf8.count <= Self.representationByteLimit else {
            throw ClipboardEditError.invalidText
        }
        guard entry.plainText != text else { return }
        entry.items = [ClipboardEntry.textPayload(text)]
        entry.plainText = text
        entry.payloadFingerprint = nil
        let next = Date(timeIntervalSinceReferenceDate: entry.modifiedAt.timeIntervalSinceReferenceDate.nextUp)
        entry.modifiedAt = max(date, next)
        entry.textEditedAt = entry.modifiedAt
        guard !entries.contains(where: { $0.id != entry.id && $0.hasSamePayload(as: entry) }) else {
            throw ClipboardEditError.duplicate
        }
        var edited = self
        edited.replace(entry)
        guard edited.entries.count == entries.count else { throw ClipboardEditError.limit }
        self = edited
    }
}

extension ClipboardEntry {
    /// A device that hasn't seen an edit folds a later copy into the original row.
    /// Recover that copy without transferring the edited row's pin or deletion aliases.
    func recapture(after winner: ClipboardEntry) -> ClipboardEntry? {
        guard let editedAt = winner.textEditedAt, capturedAt > editedAt,
              !winner.hasSamePayload(as: self), canEditClipboardText else { return nil }
        return ClipboardEntry(id: recaptureID, capturedAt: capturedAt, sourceApplication: sourceApplication,
                              items: items, plainText: plainText, sourceDeviceName: sourceDeviceName)
    }

    /// The same capture gets one identity across devices, relaunches and stale replays.
    private var recaptureID: UUID {
        let key = "snipsnap-recapture|\(fingerprint)|\(capturedAt.timeIntervalSinceReferenceDate.bitPattern)"
        let hash = SHA256.hash(data: Data(key.utf8))
        var bytes = hash.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        bytes.6 = (bytes.6 & 0x0f) | 0x80
        bytes.8 = (bytes.8 & 0x3f) | 0x80
        return UUID(uuid: bytes)
    }
}
