import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ClipboardSettingsView: View {
    @ObservedObject var history: ClipboardHistory
    @State private var pendingLimit: Int?
    @State private var invalidApp = false

    var body: some View {
        Form {
            Section {
                Picker("Return in Clipboard", selection: $history.pasteOnReturn) {
                    Text("Paste in previous app").tag(true)
                    Text("Copy").tag(false)
                }
                .accessibilityIdentifier("clipboard-default-action")
            } header: {
                Text("Keyboard")
            } footer: {
                Text("Option-Return uses the other action. Option-Shift-Return uses plain text. Without Accessibility access or a destination app, Snip Snap copies instead.")
            }

            Section {
                Toggle("Pause capture", isOn: Binding(get: { history.isPaused }, set: history.setPaused))
                Picker("Keep recent entries", selection: Binding(
                    get: { history.historyLimit },
                    set: { limit in
                        if limit < history.historyLimit { pendingLimit = limit }
                        else { history.setHistoryLimit(limit) }
                    }
                )) {
                    ForEach(ClipboardHistory.historyLimits, id: \.self) { count in
                        Text(count, format: .number).tag(count)
                    }
                }
                .accessibilityIdentifier("clipboard-history-limit")
            } header: {
                Text("History")
            } footer: {
                Text("Pins stay until you unpin them. Local files have their own limit of the same size. Storage limits can shorten history.")
            }

            Section {
                Toggle("Search text in images", isOn: Binding(
                    get: { history.imageSearchEnabled }, set: history.setImageSearchEnabled
                ))
                .accessibilityIdentifier("clipboard-image-search")
            } header: {
                Text("Search")
            } footer: {
                Text("Recognized text stays in memory on this Mac. Turning this off clears it.")
            }

            Section {
                ForEach(history.excludedApplications.keys.sorted(), id: \.self) { id in
                    let name = history.excludedApplications[id] ?? id
                    HStack {
                        VStack(alignment: .leading) {
                            Text(name)
                            Text(id).foregroundStyle(.secondary).appFont(.caption)
                        }
                        Spacer()
                        Button("Remove", systemImage: "minus.circle") {
                            history.setExcludedApplication(id, name: nil)
                        }
                        .buttonStyle(.borderless)
                        .labelStyle(.iconOnly)
                        .accessibilityLabel("Remove \(name) from excluded apps")
                    }
                }
                Button("Add Application…", systemImage: "plus", action: chooseApplication)
            } header: {
                Text("Excluded Apps")
            } footer: {
                Text("Snip Snap checks the active app and any source the clipboard reports. For sensitive copies from apps that run in the background, pause capture or use Skip Next Copy.")
            }
        }
        .formStyle(.grouped)
        .alert("Reduce clipboard history?", isPresented: Binding(
            get: { pendingLimit != nil }, set: { if !$0 { pendingLimit = nil } }
        ), presenting: pendingLimit) { limit in
            Button("Keep \(limit)", role: .destructive) { history.setHistoryLimit(limit) }
            Button("Cancel", role: .cancel) {}
        } message: { limit in
            Text("Keep up to \(limit) unpinned items and \(limit) local files. Older items will be removed now. Each time this Mac syncs, it also removes older items from synced devices. Pins stay.")
        }
        .alert("Couldn’t identify this application", isPresented: $invalidApp) {
            Button("OK") {}
        } message: {
            Text("Choose an application with a bundle identifier.")
        }
    }

    private func chooseApplication() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = .applicationDirectory
        picker.allowsMultipleSelection = true
        picker.prompt = String(localized: "Exclude")
        picker.begin { response in
            guard response == .OK else { return }
            for url in picker.urls {
                guard let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty else {
                    invalidApp = true
                    continue
                }
                let name = FileManager.default.displayName(atPath: url.path)
                history.setExcludedApplication(id, name: name)
            }
        }
    }
}
