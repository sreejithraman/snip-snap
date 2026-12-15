import SnipSnapCore
import SwiftUI

struct ClipboardPreviewDialog: View {
    @ObservedObject var history: ClipboardHistory
    let entryID: UUID
    let close: () -> Void

    var body: some View {
        let entry = history.entry(id: entryID)
        let fitsInline = entry.map {
            $0.plainText.utf8.count <= ClipboardPreviewText.inlineLimit && $0.supportsPlainText
        } ?? false
        PanelActionDialog(title: Text("Clipboard Preview"), systemImage: "eye") {
            if let entry {
                ClipboardPreviewContent(
                    entry: entry, fileStore: history.ownedFileStore, fileRevision: history.filePreviewRevision,
                    recognizedText: history.imageText(for: entry)
                )
                .id(entry.fingerprint)
                .clipboardDocumentSurface(inset: 0)
            } else {
                ContentUnavailableView("Entry unavailable", systemImage: "clipboard")
            }
        } actions: {
            AppPrimaryActionButton(action: close) { Text("Done") }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minHeight: fitsInline ? nil : 440, maxHeight: 440)
    }
}
