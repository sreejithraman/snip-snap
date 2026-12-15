import SnipSnapCore
import SwiftUI

struct ClipboardPinEditor: View {
    @ObservedObject var history: ClipboardHistory
    let entryID: UUID
    let close: () -> Void
    @State private var name = ""
    @FocusState private var focused: Bool

    private var nameIsTooLong: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).count > ClipboardPinSettings.nameLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
            Text("Name Pin").appFont(.headline)
            TextField("Pin name", text: $name)
                .focused($focused)
                .onSubmit(save)
            if history.entry(id: entryID)?.isPinned != true {
                Text("This pin is no longer available.")
            } else {
                Text("Names are searchable on this Mac. Leave blank to remove the name.")
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                if nameIsTooLong { Text("Use 80 characters or fewer.") }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                AppPrimaryActionButton(action: save) { Text("Save") }
                    .keyboardShortcut(.defaultAction)
                    .disabled(nameIsTooLong || history.entry(id: entryID)?.isPinned != true)
            }
        }
        .padding(SnipSnapSpacing.paneContentInset)
        .onAppear {
            name = history.pinSettings.names[entryID] ?? ""
            focused = true
        }
    }

    private func save() {
        guard !nameIsTooLong, history.namePin(name, id: entryID) else { return }
        close()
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
        VStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
            Text("Edit Clipboard Text").appFont(.headline)
            TextEditor(text: $text)
                .focused($focused)
                .frame(height: 160)
                .disabled(saving)
                .accessibilityLabel("Clipboard text")
                .onChange(of: text) { failure = nil }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
            } else if text.utf8.count > ClipboardHistoryState.representationByteLimit {
                Text("Use 16 MiB of text or less.")
            } else {
                VStack(alignment: .leading) {
                    if entry.hasFormatting { Text("Saving removes the original formatting.").bold() }
                    Text(history.syncIsActive
                         ? "Changes sync to your other devices. Copy the entry to use the new text."
                         : "This edits history. Copy the entry to use the new text.")
                }
                .appFont(.caption)
            }
            HStack {
                Spacer()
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
        }
        .padding(SnipSnapSpacing.paneContentInset)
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
