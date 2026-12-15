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
        guard entries.count > 1, entries.allSatisfy(\.containsOnlyText) else { return nil }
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
        let unchanged = entries.allSatisfy(history.isCurrent)
        PanelActionDialog(
            title: Text("Merge Text"), systemImage: "arrow.triangle.merge", detail: Text("\(entries.count) selected")
        ) {
            HStack {
                Text("Separate with")
                Spacer()
                Picker("Separate with", selection: $separator) {
                    ForEach(ClipboardSeparator.allCases, id: \.self) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .labelsHidden()
                .fixedSize()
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
                .frame(minHeight: 70, maxHeight: 155)
                .clipboardDocumentSurface()
                if preview.endIndex != merged.endIndex {
                    Text("Preview shortened. Copy and Paste include the full text.").appFont(.subheadline)
                }
                Text(history.recordsMergedText
                     ? "This puts the combined plain text in history. Your history limit still applies."
                     : "This copy won’t be added to history.")
                    .appFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Select text entries totaling 16 MiB or less.")
            }
        } actions: {
            Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
            if unchanged, merged != nil {
                if let pasteTitle {
                    Button { finish(.paste) } label: {
                        ClipboardPasteLabel(title: pasteTitle)
                    }
                    .accessibilityLabel(pasteTitle)
                    .help(pasteTitle)
                    .layoutPriority(-1)
                }
                AppPrimaryActionButton(action: { finish(.copy) }) {
                    Text("Copy Merged Text")
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func finish(_ action: ClipboardAction) {
        // AppKit can retain the original Return action after the picker changes the preview.
        guard entries.allSatisfy(history.isCurrent), let merged = separator.merge(entries) else { return }
        perform(ClipboardEntry(items: [ClipboardEntry.textPayload(merged)]), action)
    }
}
