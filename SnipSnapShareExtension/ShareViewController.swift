import SwiftUI
@preconcurrency import UIKit
#if DEBUG
import Observation
#endif

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        AppTypography.configureNavigationBar()
        guard let extensionContext else {
            showUnavailable()
            return
        }
        let model = ShareExtensionModel(extensionContext: extensionContext)
#if DEBUG
        observeUITestAppearance(in: model)
#endif
        let host = UIHostingController(rootView: ShareExtensionView(model: model).appFont(.body))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }

#if DEBUG
    // Safari passes the loopback fixture URL to its hosted extension in the share input.
    private func observeUITestAppearance(in model: ShareExtensionModel) {
        withObservationTracking {
            _ = model.content
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let model, Self.isDarkShareFixture(model.content) else { return }
                self?.traitOverrides.userInterfaceStyle = .dark
            }
        }
    }

    private static func isDarkShareFixture(_ text: String) -> Bool {
        let prefix = "share-page-check-dark-"
        return text.split(whereSeparator: \.isNewline).contains { line in
            guard let url = URLComponents(string: String(line)), url.scheme == "http",
                  url.host == "127.0.0.1", let port = url.port, (1...65535).contains(port),
                  let fragment = url.fragment, fragment.hasPrefix(prefix) else { return false }
            return UUID(uuidString: String(fragment.dropFirst(prefix.count))) != nil
        }
    }
#endif

    private func showUnavailable() {
        let unavailable = ContentUnavailableView(
            "Shared Storage Unavailable",
            systemImage: "externaldrive.badge.exclamationmark",
            description: Text("This build cannot access Snip Snap’s shared container.")
        )
        let host = UIHostingController(rootView: unavailable.appFont(.body))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}
