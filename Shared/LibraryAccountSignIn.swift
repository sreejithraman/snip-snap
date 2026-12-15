import SnipSnapCloud
import SwiftUI
import WebKit

struct LibraryAccountEditor: View {
    enum Action: Identifiable {
        case add
        case rename(LibraryAccount)
        case reconnect(LibraryAccount)

        var id: String {
            switch self {
            case .add: "add"
            case .rename(let account): "rename-" + account.id.uuidString
            case .reconnect(let account): "reconnect-" + account.id.uuidString
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .add: "Add Account"
            case .rename: "Rename Account"
            case .reconnect: "Sign In Again"
            }
        }
    }

    let accounts: LibraryAccounts
    let action: Action
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var name = ""
    @State private var page: AppleSignInPage?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            VStack {
                if let page {
                    AppleSignInView(page: page)
                } else if operation != nil {
                    ProgressView("Connecting to iCloud…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    fields
                }
            }
            .navigationTitle(action.title)
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                if operation == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(confirmTitle, action: submit)
                            .disabled(!canSubmit)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
#if os(macOS)
        .frame(width: page == nil ? 430 : 620, height: page == nil ? 234 : 690)
#else
        .presentationDetents(page == nil ? [.medium, .large] : [.large])
#endif
        .onAppear {
            accounts.issue = nil
            switch action {
            case .add: focused = true
            case .rename(let account):
                name = account.name
                focused = true
            case .reconnect: submit()
            }
        }
        .onDisappear { cancel() }
    }

    private var fields: some View {
        Form {
            Section {
                if case .reconnect(let account) = action {
                    Text(verbatim: account.name)
                } else {
                    TextField("Account name", text: $name)
                        .focused($focused)
                        .onSubmit { if canSubmit { submit() } }
                        .accessibilityIdentifier("account-name")
                }
            } footer: {
                switch action {
                case .add:
                    Text("Choose a name like Work or Personal for this device. You’ll sign in directly with Apple next.")
                case .rename:
                    Text("This changes the name only on this device.")
                case .reconnect:
                    Text("Use the Apple Account you used to add this library.")
                }
            }
            if let issue = accounts.issue {
                Label(issue.message, systemImage: "exclamationmark.triangle")
                    .appFont(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    private var confirmTitle: LocalizedStringKey {
        switch action {
        case .rename: "Save"
        case .add: "Continue"
        case .reconnect: "Try Again"
        }
    }

    private var canSubmit: Bool {
        if case .reconnect = action { return true }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        guard operation == nil, canSubmit else { return }
        accounts.issue = nil
        focused = false
        if name.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(LibraryAccountMenu.deviceName) == .orderedSame {
            accounts.issue = .nameInUse
            return
        }
        operation = Task {
            switch action {
            case .add:
                await accounts.add(name: name, signIn: signIn)
            case .rename(let account):
                accounts.rename(account.id, to: name)
            case .reconnect(let account):
                await accounts.reconnect(account.id, signIn: signIn)
            }
            operation = nil
            if !Task.isCancelled, accounts.issue == nil { dismiss() }
        }
    }

    private func signIn(_ url: URL) async throws -> String {
        try Task.checkCancellation()
        let login = AppleSignInPage(callbackPath: accounts.callbackPath)
        page = login
        defer { page = nil }
        return try await login.start(url)
    }

    private func cancel() {
        operation?.cancel()
        page?.finish(.failure(CancellationError()))
    }
}

/// A fresh website data store keeps a previous sign-in from selecting the next account.
@MainActor
final class AppleSignInPage: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private let callbackPath: String
    private var continuation: CheckedContinuation<String, any Error>?

    init(callbackPath: String) {
        self.callbackPath = callbackPath
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func start(_ url: URL) async throws -> String {
        let timeout = Task {
            try await Task.sleep(for: .seconds(600))
            finish(.failure(LibraryAccountIssue.signInFailed))
        }
        defer {
            timeout.cancel()
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            webView.load(URLRequest(url: url))
        }
    }

    func finish(_ result: Result<String, any Error>) {
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        switch CloudWebNavigation.policy(
            for: url, source: action.sourceFrame.request.url,
            mainFrame: action.targetFrame?.isMainFrame == true, callbackPath: callbackPath
        ) {
        case .allow: return .allow
        case .cancel: return .cancel
        case .failed: finish(.failure(LibraryAccountIssue.signInFailed))
        case .complete(let token): finish(.success(token))
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        failNavigation(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        failNavigation(error)
    }

    private func failNavigation(_ error: any Error) {
        if (error as? URLError)?.code != .cancelled {
            finish(.failure(LibraryAccountIssue.signInFailed))
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(LibraryAccountIssue.signInFailed))
    }
}

#if os(macOS)
private struct AppleSignInView: NSViewRepresentable {
    let page: AppleSignInPage
    func makeNSView(context: Context) -> WKWebView { page.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct AppleSignInView: UIViewRepresentable {
    let page: AppleSignInPage
    func makeUIView(context: Context) -> WKWebView { page.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif
