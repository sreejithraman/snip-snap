import Observation
import SnipSnapCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class ClipboardViewState {
    var onlyPinned = false
    var newestFirst = true
    /// The bar's menu asks; the page confirms.
    var confirmsClear = false
}

/// The Clipboard's view options, for whichever bar shows the Clipboard's controls.
struct ClipboardViewOptionsMenu: View {
    @Bindable var viewState: ClipboardViewState

    var body: some View {
        Menu("View options", systemImage: PageToolbarSymbol.viewOptions) {
            Section("Show") {
                Picker("Show", selection: $viewState.onlyPinned) {
                    Text("All").tag(false)
                    Text("Pinned").tag(true)
                }.pickerStyle(.inline)
            }
            Section("Sort") {
                Picker("Sort", selection: $viewState.newestFirst) {
                    Text("Newest first").tag(true)
                    Text("Oldest first").tag(false)
                }.pickerStyle(.inline)
            }
        }
        .accessibilityIdentifier("workflow-options")
    }
}

/// The Clipboard's library actions, for whichever bar shows the Clipboard's controls.
struct ClipboardActionsMenu: View {
    let viewState: ClipboardViewState
    let model: IOSClipboardModel
    let libraryModel: IOSAppModel
    let syncedContentSettings: SyncedContentSettingsModel
    let syncNow: @MainActor () async -> Void
    let settings: () -> Void

    var body: some View {
        Menu("Library actions", systemImage: PageToolbarSymbol.libraryActions) {
            Button("Clear unpinned history", systemImage: "trash", role: .destructive) { viewState.confirmsClear = true }
                .disabled(!model.entries.contains { !$0.isPinned })
            Divider()
            LibrarySyncAction(syncedContentSettings: syncedContentSettings, syncNow: syncNow)
            if libraryModel.latestFailure != nil {
                Button("Error Details", systemImage: "exclamationmark.bubble") {
                    libraryModel.showLatestErrorDetails()
                }
            }
            Button("Settings", systemImage: "gearshape", action: settings)
                .accessibilityIdentifier("settings")
        }
        .accessibilityIdentifier("library-actions")
    }
}

struct IOSClipboardView: View {
    @Environment(\.pageNavigationBar) private var navigationBar
    let model: IOSClipboardModel
    let libraryModel: IOSAppModel
    let copyShare: IOSCopyShareCoordinator
    let syncedContentSettings: SyncedContentSettingsModel
    let syncNow: @MainActor () async -> Void
    @Binding var sheet: AppSheet?
    var settings: () -> Void = {}
    var isActivePage = true
    var presentsSearchInline = true
    @State var viewState = ClipboardViewState()

    private var isSearching: Bool { isActivePage && libraryModel.isSearchPresented }
    private var showsInlineSearch: Bool { presentsSearchInline && isSearching }

    private var entries: [ClipboardEntry] {
        ClipboardViewOptions(
            onlyPinned: viewState.onlyPinned,
            newestFirst: viewState.newestFirst
        ).apply(to: model.entries)
    }

    private var emptyTitle: String {
        return viewState.onlyPinned ? String(localized: "No pinned entries") : String(localized: "Nothing captured yet")
    }

    private var emptyDetail: String {
        return viewState.onlyPinned ? String(localized: "Pin a clipboard entry to keep it here.")
            : String(localized: "Paste here to add content.")
    }

    var body: some View {
        ZStack {
            clipboardContent
                .environment(\.attachmentPreparationIsActive, isActivePage && !isSearching)
                .opacity(showsInlineSearch ? 0 : 1)
                .allowsHitTesting(!isSearching)
                .accessibilityHidden(isSearching)
            if showsInlineSearch {
                LibrarySearchView(model: libraryModel, clipboard: model, copyShare: copyShare)
            }
        }
        .modifier(CollectionScreenPresentation(
            title: String(localized: "Clipboard"),
            showsControls: !presentsSearchInline || !libraryModel.isSearchPresented,
            trailingControls: ClipboardViewOptionsMenu(viewState: viewState),
            libraryActions: ClipboardActionsMenu(
                viewState: viewState, model: model, libraryModel: libraryModel,
                syncedContentSettings: syncedContentSettings, syncNow: syncNow, settings: settings
            )
        ))
        .onChange(of: isActivePage) { _, active in
            if !active { viewState.confirmsClear = false }
        }
    }

    private var clipboardContent: some View {
        List {
            if case .shared = navigationBar {
                PageTitleRow(title: String(localized: "Clipboard"))
            }
            if let error = model.pasteErrorMessage {
                Section {
                    Label(error, systemImage: "clipboard")
                    Button("Dismiss") { model.dismissPasteError() }
                }
                .accessibilityIdentifier("clipboard-paste-error")
            }
            if let error = model.persistentErrorMessage {
                Section {
                    Label(error, systemImage: "exclamationmark.icloud")
                    Button("Retry clipboard sync") { Task { await model.synchronize() } }
                }
            }
            ForEach(entries) { entry in
                ClipboardItemRow(entry: entry, model: model, showsSyncStatus: true) {
                    copyShare.copyClipboardEntry(entry, clipboard: model, model: libraryModel)
                }
                .listRowSeparator(.hidden)
                .accessibilityValue(entry.isPinned ? String(localized: "Pinned") : "")
                .accessibilityAction(named: Text(entry.isPinned ? "Unpin" : "Pin")) {
                    Task { await model.togglePin(entry) }
                }
                .accessibilityAction(named: "Delete") {
                    Task { await model.delete(entry) }
                }
                .accessibilityAction(named: "Copy") {
                    copyShare.copyClipboardEntry(entry, clipboard: model, model: libraryModel)
                }
                .id("\(entry.id.uuidString)-\(entry.isPinned)")
                .accessibilityIdentifier("clipboard-entry-\(entry.id)")
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") {
                        copyShare.copyClipboardEntry(entry, clipboard: model, model: libraryModel)
                    }
                    Button(entry.isPinned ? "Unpin" : "Pin", systemImage: entry.isPinned ? "pin.slash" : "pin") {
                        Task { await model.togglePin(entry) }
                    }
                    Button("Delete", role: .destructive) { Task { await model.delete(entry) } }
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if entries.isEmpty && model.persistentErrorMessage == nil && model.pasteErrorMessage == nil {
                CollectionEmptyState(
                    title: emptyTitle,
                    systemImage: viewState.onlyPinned ? "pin" : "clipboard",
                    detail: emptyDetail
                )
                .accessibilityIdentifier("empty-clipboard")
            }
        }
        .confirmationDialog("Clear unpinned history?", isPresented: $viewState.confirmsClear, titleVisibility: .visible) {
            Button("Clear unpinned history", role: .destructive) { Task { await model.clear() } }
        } message: {
            Text(model.syncIsActive ? "This clears unpinned history across synced devices. Pinned items stay." : "This clears unpinned history on this device. Pinned items stay.")
        }
        .task { await model.load() }
        .refreshable { await model.synchronize() }
    }
}

struct ClipboardItemRow: View {
    let entry: ClipboardEntry
    let model: IOSClipboardModel
    var showsSyncStatus = false
    let onCopy: () -> Void

    private var title: String {
        if !entry.text.isEmpty { return entry.text }
        if !entry.ownedFiles.isEmpty { return entry.ownedFiles.map(\.name).joined(separator: ", ") }
        return entry.imageRepresentations.isEmpty ? String(localized: "Clipboard Entry") : String(localized: "Image")
    }

    var body: some View {
        IOSItemRow {
            SnipCopyControl(action: onCopy)
                .accessibilityLabel("Copy Clipboard Entry")
        } content: {
            ItemRowContent {
                ItemRowText(content: .literal(title), accessibilityIdentifier: "clipboard-text-\(entry.id)")
            } previews: {
                ClipboardItemPreviews(entry: entry, fileURLs: model.previewFileURLs(for: entry))
                    // Sync can restore bytes at the same URL; retry only the preview subtree.
                    .id(model.filePreviewRevision)
            } metadata: {
                SnipRowMetadata(date: entry.capturedAt, isPinned: entry.isPinned, sourceApplication: entry.sourceApplication)
                if showsSyncStatus {
                    if !entry.isSyncEligible {
                        Label(model.localDeviceLabel, systemImage: "iphone")
                            .appFont(.caption).foregroundStyle(.secondary)
                        if model.syncIsActive {
                            Text("Pin to sync this file").appFont(.caption).foregroundStyle(.secondary)
                        }
                    } else if model.syncIsActive && model.pendingUploadIDs.contains(entry.id) {
                        if model.syncErrorMessage != nil {
                            Label("Upload failed", systemImage: "exclamationmark.icloud")
                                .appFont(.caption).foregroundStyle(.red)
                            Button("Retry clipboard sync") { Task { await model.synchronize() } }
                                .buttonStyle(.borderless)
                        } else {
                            Label(model.isSyncing ? "Uploading…" : "Waiting for sync", systemImage: "icloud.and.arrow.up")
                                .appFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
        }
    }
}

private struct ClipboardItemPreviews: View {
    let entry: ClipboardEntry
    let fileURLs: [URL]

    var body: some View {
        CompactItemPreviews(items: previews) { preview in
            switch preview {
            case .image(let index, let data):
                ClipboardImageThumbnail(
                    data: data,
                    id: ClipboardImageThumbnailID(entry: entry, representationIndex: index)
                )
            case .file(_, let url):
                AttachmentThumbnail(url: url)
            }
        }
    }

    private var previews: [ClipboardItemPreview] {
        entry.standaloneImageRepresentations.enumerated().map { index, representation in
            ClipboardItemPreview.image(index: index, data: representation.data)
        } + fileURLs.enumerated().map { index, url in
            ClipboardItemPreview.file(index: index, url: url)
        }
    }
}

private enum ClipboardItemPreview: Identifiable {
    case image(index: Int, data: Data)
    case file(index: Int, url: URL)

    enum ID: Hashable {
        case image(Int)
        case file(Int)
    }

    var id: ID {
        switch self {
        case .image(let index, _): .image(index)
        case .file(let index, _): .file(index)
        }
    }
}
