import Observation
import SnipSnapCore
import SwiftUI

@MainActor
@Observable
final class InlineListDraft {
    enum AppearanceTab { case icon, color }
    enum Operation { case editing, saving, cancelling }

    var name: String
    var systemImage: String
    var color: SnipListColorPreset?
    let automaticColor: SnipListColorPreset?
    var appearanceTab: AppearanceTab
    var iconQuery = ""
    var operation: Operation = .editing

    // iOS already has a list ID when its new-list editor opens. Mac gets one on save.
    init(list: SnipList?, isNew: Bool, appearanceTab: AppearanceTab = .color) {
        name = isNew ? "" : (list?.name ?? "")
        systemImage = list?.systemImage ?? ""
        color = list?.color
        automaticColor = list.map { SnipList.automaticColor(for: $0.id) }
        self.appearanceTab = appearanceTab
    }

    var isSaving: Bool { operation != .editing }
    var cleanedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var accent: SnipListAppearance { SnipListAppearance(preset: color ?? automaticColor) }

    func preview(over list: SnipList) -> SnipList {
        var preview = list
        if !cleanedName.isEmpty { preview.name = cleanedName }
        preview.systemImage = systemImage
        preview.color = color
        return preview
    }
}

struct ListAppearanceTabs: View {
    @Binding var selection: InlineListDraft.AppearanceTab

    var body: some View {
        Picker("List appearance", selection: $selection) {
            Text("Icon").tag(InlineListDraft.AppearanceTab.icon)
            Text("Color").tag(InlineListDraft.AppearanceTab.color)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("list-appearance-picker")
    }
}

struct ListEditorActions: View {
    let draft: InlineListDraft
    let isNew: Bool
    var canSave = true
    let cancel: () -> Void
    let save: () -> Void
    @Environment(\.self) private var environment
#if os(iOS)
    @ScaledMetric(relativeTo: .body) private var symbolSize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var labelSize: CGFloat = 20
#endif

    var body: some View {
        HStack(spacing: SnipSnapSpacing.relatedContent) {
#if os(macOS)
            Spacer(minLength: 0)
            Button("Cancel", action: cancel)
                .buttonStyle(.glass)
                .tint(nil as Color?)
                .keyboardShortcut(.cancelAction)
#else
            Button(role: .cancel, action: cancel) {
                Image(systemName: "xmark")
                    .font(.system(size: symbolSize, weight: .medium))
                    .frame(width: labelSize, height: labelSize)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel(isNew ? "Cancel new list" : "Cancel list editing")
            .accessibilityIdentifier(isNew ? "cancel-new-list" : "cancel-list-editing")
#endif
            Button(action: save) { saveLabel }
                .buttonStyle(.glassProminent)
                .tint(draft.accent.controlTint)
                .foregroundStyle(canSave ? draft.accent.filledControlLabel(in: environment) : .secondary)
#if os(macOS)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
#else
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel(draft.isSaving ? "Saving…" : isNew ? "Create list" : "Save list")
                .accessibilityIdentifier("save-list")
#endif
        }
#if os(macOS)
        .controlSize(.large)
        .buttonBorderShape(.capsule)
#else
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .trailing)
#endif
    }

    private var saveLabel: some View {
#if os(macOS)
        Group {
            if draft.isSaving { Text("Saving…") }
            else if isNew { Text("Create") }
            else { Text("Save") }
        }
        .fontWeight(.semibold)
        .frame(minWidth: 56)
#else
        Group {
            if draft.isSaving {
                ProgressView().tint(draft.accent.filledControlLabel(in: environment))
            } else {
                Image(systemName: "checkmark")
                    .font(.system(size: symbolSize, weight: .semibold))
            }
        }
        .frame(width: labelSize, height: labelSize)
#endif
    }
}
