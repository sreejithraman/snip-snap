import SnipSnapCore
import SwiftUI

enum ClipboardSeparator: CaseIterable {
    case lines, paragraphs, spaces, commas, none

    var title: String {
        switch self {
        case .lines: String(localized: "New line")
        case .paragraphs: String(localized: "Blank line")
        case .spaces: String(localized: "Space")
        case .commas: String(localized: "Comma and space")
        case .none: String(localized: "None")
        }
    }

    var separator: String {
        switch self {
        case .lines: "\n"
        case .paragraphs: "\n\n"
        case .spaces: " "
        case .commas: ", "
        case .none: ""
        }
    }

    func merge(_ entries: [ClipboardEntry]) -> String? {
        guard entries.count > 1, entries.allSatisfy(\.supportsPlainText) else { return nil }
        var remaining = ClipboardHistoryState.representationByteLimit - separator.utf8.count * (entries.count - 1)
        for entry in entries {
            guard entry.plainText.utf8.count <= remaining else { return nil }
            remaining -= entry.plainText.utf8.count
        }
        return entries.map(\.plainText).joined(separator: separator)
    }
}

struct ClipboardMergeDialog: View {
    @ObservedObject var history: ClipboardHistory
    let entries: [ClipboardEntry]
    let pasteTitle: String?
    let close: () -> Void
    let perform: (ClipboardEntry, ClipboardAction) -> Void
    @State private var separator = ClipboardSeparator.lines

    var body: some View {
        let merged = separator.merge(entries)
        let unchanged = entries.allSatisfy { history.entry(id: $0.id)?.fingerprint == $0.fingerprint }
        VStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
            Text("Merge Text").appFont(.headline)
            Picker("Separate with", selection: $separator) {
                ForEach(ClipboardSeparator.allCases, id: \.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            if !unchanged {
                Text("A selected entry changed. Select the entries again.")
            } else if let merged {
                let preview = merged.prefix(4_096)
                ScrollView {
                    Text(verbatim: String(preview))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 155)
                if preview.endIndex != merged.endIndex {
                    Text("Preview shortened. Copy and Paste include the full text.").appFont(.caption)
                }
                Text("This puts the combined plain text in history. Your history limit still applies.")
                    .appFont(.caption)
            } else {
                Text("Select text entries totaling 16 MiB or less.")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                if unchanged, let merged {
                    if let pasteTitle {
                        Button(pasteTitle) { finish(merged, action: .paste) }
                            .lineLimit(1)
                            .help(pasteTitle)
                    }
                    AppPrimaryActionButton(action: { finish(merged, action: .copy) }) {
                        Text("Copy Merged Text")
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(SnipSnapSpacing.paneContentInset)
    }

    private func finish(_ merged: String, action: ClipboardAction) {
        guard entries.allSatisfy({ history.entry(id: $0.id)?.fingerprint == $0.fingerprint }) else { return }
        perform(ClipboardEntry(items: [ClipboardEntry.textPayload(merged)]), action)
    }
}
