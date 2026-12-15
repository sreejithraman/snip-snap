import SnipSnapCore
import SwiftUI

struct ClipboardPreviewDialog: View {
    @ObservedObject var history: ClipboardHistory
    let entryID: UUID
    let close: () -> Void

    var body: some View {
        PanelActionDialog(title: Text("Clipboard Preview"), systemImage: "eye") {
            if let entry = history.entry(id: entryID) {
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
        .frame(height: 440)
    }
}
