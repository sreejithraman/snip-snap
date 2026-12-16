import SnipSnapCore
import SwiftUI

extension View {
    func clipboardDocumentSurface(inset: CGFloat = SnipSnapSpacing.controlContentInset) -> some View {
        let shape = RoundedRectangle(cornerRadius: SnipSnapSpacing.controlContentInset, style: .continuous)
        return padding(inset)
            .background(SnipSnapColors.clipboardDocument, in: shape)
            .overlay {
                shape.strokeBorder(PanelEdgeStyle.content.color, lineWidth: PanelEdgeStyle.content.width)
                    .allowsHitTesting(false)
            }
    }
}

struct ClipboardTextEditor: View {
    @ObservedObject var history: ClipboardHistory
    let entry: ClipboardEntry
    let close: () -> Void
    @State private var text = ""
    @State private var failure: String?
    @State private var saving = false
    @FocusState private var focused: Bool

    var body: some View {
        PanelActionDialog(title: Text("Edit Clipboard Text"), systemImage: "square.and.pencil") {
            TextEditor(text: $text)
                .focused($focused)
                .scrollContentBackground(.hidden)
                .frame(height: 124)
                .clipboardDocumentSurface()
                .disabled(saving)
                .accessibilityLabel("Clipboard text")
                .onChange(of: text) { failure = nil }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
            } else if text.utf8.count > ClipboardHistoryState.representationByteLimit {
                Text("Use 16 MiB of text or less.")
            } else {
                VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent / 2) {
                    if entry.hasFormatting {
                        Label("Saving removes the original formatting.", systemImage: "exclamationmark.triangle")
                            .appFont(.subheadline, weight: .semibold)
                    }
                    Text(history.syncIsActive
                         ? "Changes sync to your other devices. Copy the entry to use the new text."
                         : "This edits history. Copy the entry to use the new text.")
                        .appFont(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            Button("Cancel", role: .cancel, action: close)
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
            AppPrimaryActionButton(action: save) {
                Text(entry.hasFormatting ? "Save Plain Text" : "Save")
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(saving || text.isEmpty || text == entry.plainText ||
                      text.utf8.count > ClipboardHistoryState.representationByteLimit)
        }
        .onAppear {
            text = entry.plainText
            focused = true
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await history.editText(of: entry, to: text)
                close()
            } catch ClipboardEditError.changed {
                failure = String(localized: "This entry changed or was removed. Reopen it to edit the latest version.")
            } catch ClipboardEditError.duplicate {
                failure = String(localized: "An entry with this text already exists.")
            } catch ClipboardEditError.limit {
                failure = String(localized: "This edit would remove other entries. Try shorter text.")
            } catch {
                failure = String(localized: "Couldn’t save your changes. Try again.")
            }
        }
    }
}
