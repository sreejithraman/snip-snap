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

/// Edits a Clipboard entry's text in its row, as snips are edited in a list:
/// Return saves, Shift-Return adds a line, Escape cancels.
struct ClipboardInlineTextEditor: View {
    @Environment(\.self) private var environment
    @ObservedObject var history: ClipboardHistory
    let entry: ClipboardEntry
    let close: () -> Void
    @State private var text = ""
    @State private var failure: String?
    @State private var saving = false
    @State private var focused = false

    private var isTooLong: Bool { text.utf8.count > ClipboardHistoryState.representationByteLimit }
    private var canSave: Bool { !saving && !text.isEmpty && !isTooLong }
    private var appearance: SnipListAppearance { SnipListAppearance(preset: nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent) {
            PanelMultilineTextInput(
                "Clipboard text",
                text: $text,
                lineRange: PanelInlineEditMetrics.textLineRange,
                lineSpacing: 2,
                isFocused: focused,
                isAcceptingKeyboardInput: !saving,
                startsWithCaretAtEnd: true,
                onFocusChange: { focused = $0 },
                // Pasting into a Clipboard entry keeps it text: no images or attachments.
                readPastedImages: { [] },
                readPastedText: { nil },
                onSubmit: save
            )
            .onKeyPress(.escape) {
                cancel()
                return .handled
            }
            .onChange(of: text) { failure = nil }
            .accessibilityLabel("Clipboard text")
            if let note {
                Label(note, systemImage: "exclamationmark.triangle")
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: SnipSnapSpacing.relatedContent) {
                Spacer(minLength: SnipSnapSpacing.relatedContent)
                PanelInlineEditCommitButtons(
                    saveTitle: entry.hasFormatting
                        ? String(localized: "Save Plain Text") : String(localized: "Save"),
                    canSave: canSave,
                    tint: appearance.controlTint,
                    labelColor: appearance.filledControlLabel(in: environment),
                    cancel: cancel,
                    save: save
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            text = entry.plainText
            Task { @MainActor in
                await Task.yield()
                focused = true
            }
        }
    }

    private var note: String? {
        if let failure { return failure }
        if isTooLong { return String(localized: "Use 16 MiB of text or less.") }
        if entry.hasFormatting { return String(localized: "Saving removes the original formatting.") }
        return nil
    }

    private func cancel() {
        guard !saving else { return }
        close()
    }

    private func save() {
        guard canSave else { return }
        guard text != entry.plainText else { return close() }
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
