import SnipSnapCloud
import SnipSnapCore
import SwiftUI

extension EnvironmentValues {
    @Entry var libraryAccounts: LibraryAccounts? = nil
}

struct LibraryAccountMenu: View {
#if os(macOS)
    var availableWidth: CGFloat = .infinity
#endif
    var reportIssue: ((LibraryAccountIssue) -> Void)? = nil
    @Environment(\.libraryAccounts) private var accounts
    @State private var alert: LibraryAccountIssue?

    static var deviceName: String {
#if os(macOS)
        String(localized: "This Mac")
#else
        UIDevice.current.userInterfaceIdiom == .pad
            ? String(localized: "This iPad") : String(localized: "This iPhone")
#endif
    }

    var body: some View {
        if let accounts, !accounts.accounts.isEmpty {
            let name = accounts.selected?.name ?? Self.deviceName
            Menu {
                Picker("Switch account", selection: selection(in: accounts)) {
                    Text(verbatim: Self.deviceName).tag(UUID?.none)
                    ForEach(accounts.accounts) { account in
                        Text(verbatim: account.name).tag(Optional(account.id))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack(spacing: 5) {
                    Text(verbatim: name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .appFont(.subheadline, weight: .medium)
                    Image(systemName: "chevron.down")
                        .imageScale(.small)
                }
#if os(macOS)
                .padding(.horizontal, 9)
                .frame(minHeight: PanelControlMetrics.floatingRowHeight)
                .contentShape(Capsule())
#else
                .frame(maxWidth: 144)
                .fixedSize(horizontal: false, vertical: true)
#endif
            }
            .menuIndicator(.hidden)
#if os(macOS)
            .buttonStyle(.plain)
            .frame(maxWidth: min(120, availableWidth))
            .frame(height: PanelControlMetrics.floatingRowHeight)
            .panelGlassSurface(in: Capsule(), interactive: true, tint: SnipSnapColors.nestedGlassTint)
            .help(name)
#endif
            .disabled(accounts.isBusy)
            .accessibilityLabel("Switch account")
            .accessibilityValue(Text(verbatim: name))
            .accessibilityIdentifier("library-account-menu")
            .alert("Couldn’t switch accounts", isPresented: Binding(
                get: { alert != nil }, set: { if !$0 { alert = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alert?.message ?? "")
            }
        }
    }

    private func selection(in accounts: LibraryAccounts) -> Binding<UUID?> {
        Binding(get: { accounts.selectedID }, set: { id in
            accounts.issue = nil
            accounts.select(id)
            if let issue = accounts.issue, let reportIssue { reportIssue(issue) }
            else { alert = accounts.issue }
        })
    }
}

struct LibraryAccountPresentation {
    enum Confirmation {
        case signOut(id: UUID, name: String)
        case resume(LibraryAccount)

        @MainActor var title: LocalizedStringKey {
            switch self {
            case .signOut(_, let name): "Sign out of \(name)?"
            case .resume(let account): "Resume sync for \(account.name)?"
            }
        }
    }

    var editor: LibraryAccountEditor.Action?
    var confirmation: Confirmation?
}

// Attach once to the settings form. Section modifiers can be repeated for each row.
struct LibraryAccountDialogs: ViewModifier {
    @Environment(\.libraryAccounts) private var accounts
    @Binding var presentation: LibraryAccountPresentation

    func body(content: Content) -> some View {
        content
            .sheet(item: $presentation.editor) { action in
                if let accounts { LibraryAccountEditor(accounts: accounts, action: action) }
            }
            .confirmationDialog(
                presentation.confirmation?.title ?? "",
                isPresented: Binding(get: { presentation.confirmation != nil }, set: { if !$0 { presentation.confirmation = nil } }),
                titleVisibility: .visible, presenting: presentation.confirmation
            ) { confirmation in
                switch confirmation {
                case .signOut(let id, _):
                    Button("Sign Out", role: .destructive) {
                        Task { await accounts?.signOut(id) }
                    }
                case .resume(let account):
                    Button("Resume Sync") {
                        Task { await account.resumeAfterReset() }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { confirmation in
                switch confirmation {
                case .signOut:
                    Text("This library will be hidden. Its files and unsynced edits stay on this device until you sign in to the same account again. Nothing is deleted from iCloud.")
                case .resume:
                    Text("Snip Snap will merge this device’s copy with iCloud. Snips removed during the reset may return on your other devices.")
                }
            }
    }
}

struct LibraryAccountSettings: View {
    @Environment(\.libraryAccounts) private var accounts
    @Binding var presentation: LibraryAccountPresentation

    var body: some View {
        if let accounts, accounts.canAdd || !accounts.accounts.isEmpty || !accounts.unavailableAccounts.isEmpty
            || accounts.shareUnavailable || accounts.issue != nil {
            Section {
                ForEach(accounts.accounts) { account in
                    row(account, in: accounts)
                }
                ForEach(accounts.unavailableAccounts) { account in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: account.name).lineLimit(2)
                            Text("Library unavailable").appFont(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Sign Out…", role: .destructive) {
                            presentation.confirmation = .signOut(id: account.id, name: account.name)
                        }
                        .disabled(accounts.isBusy)
                    }
                }
                if accounts.shareUnavailable {
                    Label("Sharing to Snip Snap is unavailable. Reopen the app to try again.",
                          systemImage: "exclamationmark.triangle")
                        .appFont(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if accounts.canAdd {
                    Button {
                        accounts.issue = nil
                        presentation.editor = .add
                    } label: {
                        Label("Add iCloud Account", systemImage: "person.badge.plus")
                    }
                    .disabled(accounts.isBusy)
                    .accessibilityIdentifier("add-icloud-account")
                }
                if let issue = accounts.issue, presentation.editor == nil {
                    Label(issue.message, systemImage: "exclamationmark.triangle")
                        .appFont(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Additional Accounts")
            } footer: {
                Text("Each account has its own snips, lists and attachments. Clipboard stays with this device’s iCloud account.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ account: LibraryAccount, in accounts: LibraryAccounts) -> some View {
        HStack(spacing: 10) {
            Image(systemName: account.id == accounts.selectedID ? "checkmark.circle.fill" : "icloud")
                .foregroundStyle(account.id == accounts.selectedID ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: account.name).lineLimit(2)
                Text(account.settings.statusTitle)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                if case .failed = account.settings.state {
                    Text(account.needsSignIn ? String(localized: "Sign in again to resume sync.") : account.settings.detail)
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if account.needsSignIn {
                Button("Sign In") { presentation.editor = .reconnect(account) }
                    .buttonStyle(.bordered)
            }
            Menu {
                if account.id != accounts.selectedID {
                    Button("Switch to Account", systemImage: "arrow.left.arrow.right") {
                        accounts.issue = nil
                        accounts.select(account.id)
                    }
                }
                if account.settings.state == .failed(.iCloudDataReset) {
                    Button("Resume Sync…", systemImage: "arrow.triangle.2.circlepath") {
                        presentation.confirmation = .resume(account)
                    }
                } else if !account.needsSignIn {
                    Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await account.retry() }
                    }
                    .disabled(!account.canSyncNow)
                }
                if accounts.canAdd {
                    Button("Sign In Again", systemImage: "person.crop.circle") { presentation.editor = .reconnect(account) }
                }
                Button("Rename", systemImage: "pencil") { presentation.editor = .rename(account) }
                Divider()
                Button("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    presentation.confirmation = .signOut(id: account.id, name: account.name)
                }
            } label: {
                Image(systemName: "ellipsis.circle").imageScale(.large)
                    .frame(minWidth: 28, minHeight: 28)
                    .contentShape(.rect)
            }
#if os(macOS)
            .menuStyle(.borderlessButton)
            .fixedSize()
#endif
            .menuIndicator(.hidden)
            .accessibilityLabel("Manage \(account.name)")
        }
        .disabled(accounts.isBusy)
    }
}

extension LibraryAccountIssue {
    var message: String {
        switch self {
        case .nameInUse: String(localized: "Choose a different name for this account.")
        case .invalidName: String(localized: "Enter a name between 1 and 60 characters.")
        case .deviceAccount: String(localized: "That’s this device’s iCloud account. Sign in with a different account.")
        case .checkDevice: String(localized: "Couldn’t check this device’s iCloud account. Try again later.")
        case .alreadyAdded: String(localized: "This iCloud account is already in Snip Snap.")
        case .wrongAccount: String(localized: "Sign in with the same Apple Account you used for this library.")
        case .signInFailed: String(localized: "Couldn’t sign in to iCloud. Check your connection and try again.")
        case .unavailable: String(localized: "Couldn’t open the account. Reopen Snip Snap and try again.")
        case .credentialUnavailable: String(localized: "Couldn’t save your sign-in to Keychain. Unlock this device and try again.")
        case .finishEditing: String(localized: "Finish editing or saving your changes first.")
        case .signOutFailed: String(localized: "Couldn’t finish signing out. Unlock this device and reopen Snip Snap.")
        }
    }
}
