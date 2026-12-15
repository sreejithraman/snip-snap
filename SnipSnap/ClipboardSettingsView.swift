import SwiftUI

struct ClipboardSettingsView: View {
    @AppStorage("clipboardPasteOnReturn") private var pasteOnReturn = true

    var body: some View {
        Form {
            Section {
                Picker("Return in Clipboard", selection: $pasteOnReturn) {
                    Text("Paste in previous app").tag(true)
                    Text("Copy").tag(false)
                }
                .accessibilityIdentifier("clipboard-default-action")
            } header: {
                Text("Keyboard")
            } footer: {
                Text("Option-Return uses the other action. Option-Shift-Return uses plain text. Without Accessibility access or a destination app, Snip Snap copies instead.")
            }
        }
        .formStyle(.grouped)
    }
}
