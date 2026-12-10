import SnipSnapCore
import SwiftUI

struct LibraryActionsMenu: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: IOSAppModel
    let settings: () -> Void
    @Binding var editMode: EditMode
    let syncedContentSettings: SyncedContentSettingsModel
    let syncNow: @MainActor () async -> Void
    var reviewRecoveredEdits: (() -> Void)?
    var editSelectedList: (() -> Void)?
    let deleteList: (UUID) async -> Void
    var anchorsDevelopmentBadge = false
    @State private var deletion = ListDeletionPrompt()

    var body: some View {
        menu.listDeletionConfirmation(
            list: deletion.list, isPresented: $deletion.isPresented, delete: deletion.deleteAction(deleteList)
        )
    }

    private var menu: some View {
        LibraryActionsButton(anchorsDevelopmentBadge: anchorsDevelopmentBadge) { menuActions }
    }

    @ViewBuilder
    private var menuActions: some View {
        if let listID = model.selectedPage.listID {
            Button(
                editMode.isEditing ? "Cancel" : "Select",
                systemImage: "square.stack"
            ) {
                guard model.yieldUnchangedSnipEdit() else { return }
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    let wasSelecting = editMode.isEditing
                    model.endSelectingSnips()
                    editMode = wasSelecting ? .inactive : .active
                }
            }
            .disabled(
                model.holdsSnipEdit
                    || (!editMode.isEditing && model.visibleSnips(in: listID).isEmpty)
            )
            .accessibilityIdentifier("select-snips")
            Divider()
            if listID != SnipList.inboxID, let editSelectedList {
                Button("Edit List…", systemImage: "pencil", action: editSelectedList)
                Button("Delete List", systemImage: "trash", role: .destructive) {
                    model.haptics.invalidatePendingFeedback()
                    deletion.present(listID, in: model.lists)
                }
                Divider()
            }
        }
        if let reviewRecoveredEdits {
            Button("Needs attention", systemImage: "exclamationmark.bubble", action: reviewRecoveredEdits)
                .accessibilityIdentifier("needs-attention")
            Divider()
        }
        LibrarySyncAction(syncedContentSettings: syncedContentSettings, syncNow: syncNow)

        if model.latestFailure != nil {
            Button("Error Details", systemImage: "exclamationmark.bubble") {
                model.showLatestErrorDetails()
            }
            .accessibilityIdentifier("latest-error-details")
        }
        Button("Settings", systemImage: "gearshape", action: settings)
            .accessibilityIdentifier("settings")
    }
}

/// The Delete List confirmation's target, fixed when it's presented, so a selection change while it's
/// up can't change which list it names or deletes.
struct ListDeletionPrompt {
    var isPresented = false
    private(set) var list = SnipList.inbox

    /// Presents the confirmation for the menu's list, or does nothing if that list has since gone.
    mutating func present(_ listID: UUID, in lists: [SnipList]) {
        guard let list = lists.first(where: { $0.id == listID }) else { return }
        self.list = list
        isPresented = true
    }

    /// The confirmation's Delete action, bound to the presented list.
    @MainActor
    func deleteAction(_ deleteList: @escaping (UUID) async -> Void) -> () -> Void {
        let listID = list.id
        return { Task { await deleteList(listID) } }
    }
}

private struct ListContextActions: ViewModifier {
    let list: SnipList
    let beforeDelete: () -> Void
    let edit: () -> Void
    let delete: () -> Void
    @State private var confirmsDeletion = false

    func body(content: Content) -> some View {
        content
            .contextMenu {
                if list.id != SnipList.inboxID {
                    Button("Edit List…", systemImage: "pencil", action: edit)
                    Divider()
                    Button("Delete List", systemImage: "trash", role: .destructive) {
                        beforeDelete()
                        confirmsDeletion = true
                    }
                }
            }
            .listDeletionConfirmation(list: list, isPresented: $confirmsDeletion, delete: delete)
    }
}

extension View {
    func listContextActions(list: SnipList, beforeDelete: @escaping () -> Void, edit: @escaping () -> Void, delete: @escaping () -> Void) -> some View {
        modifier(ListContextActions(list: list, beforeDelete: beforeDelete, edit: edit, delete: delete))
    }

    func listDeletionConfirmation(list: SnipList, isPresented: Binding<Bool>, delete: @escaping () -> Void) -> some View {
        alert("Delete \(list.displayName)?", isPresented: isPresented) {
            Button("Delete List", role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The snips in this list will move to Inbox.")
        }
    }
}

#if DEBUG
/// A page's library actions button. Development builds hang their badge on the compact bar's,
/// so every page there draws the same button.
struct LibraryActionsButton<Actions: View>: View {
    var anchorsDevelopmentBadge = false
    @ViewBuilder let actions: Actions

    var body: some View {
#if DEBUG
        if anchorsDevelopmentBadge {
            Menu {
                actions
            } label: {
                Image(systemName: PageToolbarSymbol.libraryActions)
                    .frame(width: 32, height: 32)
                    .accessibilityLabel("Library actions")
            }
            .anchorPreference(key: DevelopmentMenuBoundsKey.self, value: .bounds) { $0 }
            .accessibilityIdentifier("library-actions")
        } else {
            standard
        }
#else
        standard
#endif
    }

    private var standard: some View {
        Menu("Library actions", systemImage: PageToolbarSymbol.libraryActions) { actions }
            .accessibilityIdentifier("library-actions")
    }
}

struct DevelopmentMenuBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
#endif

struct LibrarySyncAction: View {
    let syncedContentSettings: SyncedContentSettingsModel
    let syncNow: @MainActor () async -> Void

    var body: some View {
        if syncedContentSettings.mode == .iCloudSync {
            Button("Sync", systemImage: "arrow.triangle.2.circlepath") {
                Task {
                    guard syncedContentSettings.canSyncNow else { return }
                    await syncNow()
                }
            }
            .disabled(!syncedContentSettings.canSyncNow)
            .accessibilityIdentifier("sync-icloud")
        }
    }
}
