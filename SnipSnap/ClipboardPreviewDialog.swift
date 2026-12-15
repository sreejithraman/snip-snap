import SnipSnapCore
import SwiftUI

struct ClipboardPreviewDialog: View {
    @ObservedObject var history: ClipboardHistory
    let entryID: UUID
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Clipboard Preview").appFont(.headline)
                Spacer()
                Button("Done", action: close)
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if let entry = history.entry(id: entryID) {
                ClipboardPreviewContent(
                    entry: entry, fileStore: history.ownedFileStore, fileRevision: history.filePreviewRevision,
                    recognizedText: history.imageText(for: entry)
                )
                    .id(entry.fingerprint)
            } else {
                ContentUnavailableView("Entry unavailable", systemImage: "clipboard")
            }
        }
        .frame(height: 440)
    }
}
