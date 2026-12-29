import Foundation
import SnipSnapCore
import SwiftUI
import UIKit

#if DEBUG
@MainActor
enum ListPageBodyProbe {
    static var didEvaluate: ((IOSAppModel, UUID, Bool) -> Void)?
}

/// Samples native page layout while XCTest's synchronous drag owns the test process.
struct PageLayoutUITestProbe: UIViewControllerRepresentable {
    let name: String
    let listID: UUID

    func makeUIViewController(context: Context) -> Controller { Controller(name: name, listID: listID) }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.name = name
        controller.listID = listID
        controller.pageList = context.environment.pageList
        controller.view.accessibilityIdentifier = "page-layout-\(name)"
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.displayLink?.invalidate()
    }

    final class Controller: UIViewController {
        var name: String
        var listID: UUID
        var displayLink: CADisplayLink?
        private var samples: [[String: CGFloat]] = []

        init(name: String, listID: UUID) {
            self.name = name
            self.listID = listID
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func loadView() {
            let probe = ProbeView()
            probe.isAccessibilityElement = true
            probe.accessibilityIdentifier = "page-layout-\(name)"
            probe.read = { [weak self] in
                guard let self, let data = try? JSONEncoder().encode(samples) else { return "[]" }
                return String(decoding: data, as: UTF8.self)
            }
            view = probe
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            guard parent != nil, displayLink == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(sample))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        @objc private func sample() {
            guard let navigationController, let window = view.window else { return }
            let toolbarItems = navigationController.topViewController?.navigationItem.trailingItemGroups
                .flatMap(\.barButtonItems) ?? []
            var hasVerticalBar = false
            if #available(iOS 27.1, *), let scene = window.windowScene {
                hasVerticalBar = scene.traitCollection.verticalBarEdge != .unspecified
            }
            var value: [String: CGFloat] = [
                "navigationBarHeight": navigationController.navigationBar.bounds.height,
                "toolbarItemCount": CGFloat(toolbarItems.count),
                "hasVerticalBar": hasVerticalBar ? 1 : 0,
                "windowBottomInset": window.safeAreaInsets.bottom,
                "reduceMotion": UIAccessibility.isReduceMotionEnabled ? 1 : 0
            ]
            // The bar's controls, sampled whether or not this page shows: where each shows,
            // whether it shows, and which view draws it. A new view means UIKit rebuilt the
            // control, which blinks.
            for (key, identifier) in [("options", "workflow-options"), ("actions", "library-actions")] {
                guard let control = control(identifiedAs: identifier, items: toolbarItems, in: navigationController.view) else {
                    value["\(key)Shown"] = 0
                    continue
                }
                let frame = control.convert(control.bounds, to: window)
                value["\(key)X"] = frame.midX
                value["\(key)Y"] = frame.midY
                value["\(key)Shown"] = control.isVisibleOnScreen ? 1 : 0
                value["\(key)View"] = CGFloat(viewNumber(for: control))
            }
            if let list = pageList?.list, list.window === window {
                value.merge(pageValues(of: list, in: window)) { $1 }
            }
            // Whether the shared bar follows this page's list for its scroll edge, told by the
            // list's own identifier rather than by the page's handle.
            let barList = navigationController.topViewController?.contentScrollView(for: .top)
            value["barFollowsList"] = barList?.accessibilityIdentifier == "snip-list-\(listID.uuidString)" ? 1 : 0
            if samples.last != value { samples.append(value) }
            if samples.count > 1000 { samples.removeFirst() }
        }

        /// This page's layout while any of it shows.
        private func pageValues(of list: UICollectionView, in window: UIWindow) -> [String: CGFloat] {
            let pageX = list.convert(list.bounds, to: window).minX
            let title = IndexPath(item: 0, section: 0)
            guard abs(pageX) < window.bounds.width,
                  let cell = list.visibleCells
                    .filter({ list.indexPath(for: $0) != title })
                    .min(by: { $0.frame.minY < $1.frame.minY }) else { return [:] }
            var value: [String: CGFloat] = [
                "pageX": pageX,
                "collectionWidth": list.bounds.width,
                "viewportHeight": list.bounds.height,
                "contentHeight": list.contentSize.height,
                "snipWidth": cell.contentView.bounds.width,
                "snipHeight": cell.contentView.bounds.height,
                "trailingSafeArea": list.safeAreaInsets.right,
                "cellSafeWidth": cell.safeAreaLayoutGuide.layoutFrame.width,
                "contentOffsetY": list.contentOffset.y
            ]
            // The page's title is its list's first row. Wherever that row is on screen below the
            // bar, count how much of it draws: a missing, hidden or faded row counts as none.
            if let row = list.layoutAttributesForItem(at: title) {
                let shown = list.convert(list.bounds, to: window)
                    .inset(by: UIEdgeInsets(top: list.adjustedContentInset.top, left: 0, bottom: 0, right: 0))
                    .intersection(window.bounds)
                let area = list.convert(row.frame, to: window).intersection(shown)
                if !area.isNull, !area.isEmpty {
                    let drawn = list.cellForItem(at: title)?.contentView.isDrawn ?? false
                    value["visibleTitleHeight"] = drawn ? area.height : 0
                }
            }
            return value
        }

        weak var pageList: PageListHandle?

        /// A bar control's view: a SwiftUI control hosts its own view in the item; UIKit draws the
        /// rest as buttons that carry the identifier. Searched again only once a view leaves the window.
        private func control(identifiedAs identifier: String, items: [UIBarButtonItem], in root: UIView) -> UIView? {
            if let hosted = items.first(where: { $0.accessibilityIdentifier == identifier })?.customView { return hosted }
            if let cached = controlViews.last(where: { $0.accessibilityIdentifier == identifier }), cached.window != nil {
                return cached
            }
            return root.firstDescendant(identifiedAs: identifier)
        }

        /// Held so a new control can't reuse a released one's address.
        private var controlViews: [UIView] = []

        private func viewNumber(for view: UIView) -> Int {
            if let index = controlViews.firstIndex(where: { $0 === view }) { return index + 1 }
            controlViews.append(view)
            return controlViews.count
        }
    }

    final class ProbeView: UIView {
        var read: (() -> String)?
        override var accessibilityValue: String? {
            get { read?() }
            set {}
        }
    }
}

private extension UIView {
    func firstDescendant(identifiedAs identifier: String) -> UIView? {
        if accessibilityIdentifier == identifier { return self }
        return subviews.lazy.compactMap { $0.firstDescendant(identifiedAs: identifier) }.first
    }

    /// Whether the view draws: in a window, and unhidden and opaque up its ancestors.
    var isDrawn: Bool {
        guard window != nil else { return false }
        var view: UIView? = self
        while let current = view {
            if current.isHidden || current.alpha < 0.99 { return false }
            view = current.superview
        }
        return true
    }

    /// Whether the view draws on screen: drawn, and inside the window.
    var isVisibleOnScreen: Bool {
        guard isDrawn, let window else { return false }
        return window.bounds.intersects(convert(bounds, to: window))
    }
}

actor RecoveryUITestSnipLibrary: SnipLibrary {
    private let listID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let snipID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private let recoveredSnipID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    private let recoveredListID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    private var snips: [Snip]
    private var lists: [SnipList]
    private var recovery: SnipRecoverySnapshot

    init() {
        let list = SnipList(
            id: listID,
            name: "Server Notes",
            systemImage: "folder",
            position: 1
        )
        let current = Snip(
            id: snipID,
            content: "Current text from iCloud",
            origin: .quickEntry,
            listID: listID
        )
        let recoveredValue = Snip(
            id: recoveredSnipID,
            content: "Recovered text from this device",
            origin: .quickEntry,
            source: SnipSource(applicationName: "Notes"),
            listID: listID,
            isDone: true
        )
        snips = [current]
        lists = [.inbox, list]
        recovery = SnipRecoverySnapshot(
            pendingSnips: [
                RecoveredSnip(
                    id: recoveredSnipID,
                    currentSnipID: snipID,
                    recovered: recoveredValue,
                    conflictingFields: [.text, .source, .done]
                )
            ],
            pendingLists: [
                RecoveredListEdit(
                    id: recoveredListID,
                    currentListID: listID,
                    recovered: SnipList(
                        id: listID,
                        name: "Recovered Notes",
                        systemImage: "star",
                        position: list.position,
                        sortKey: list.sortKey
                    ),
                    conflictingFields: [.name, .icon]
                )
            ]
        )
    }

    func snapshot(sortedBy sortMode: SnipSortMode) -> SnipLibrarySnapshot {
        SnipLibrarySnapshot(snips: Snip.sorted(snips, by: sortMode), lists: lists)
    }

    func checkedSnapshot(sortedBy sortMode: SnipSortMode) -> SnipLibrarySnapshot {
        snapshot(sortedBy: sortMode)
    }

    func perform(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) throws -> SnipLibraryUpdate {
        guard case .pruneAttachments = command else {
            throw SnipLibraryError.storeUnavailable
        }
        return SnipLibraryUpdate(snapshot: snapshot(sortedBy: sortMode), outcome: .none)
    }

    func recoverySnapshot(in scope: SnipRecoveryScope) -> SnipRecoverySnapshot {
        recovery
    }

    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice,
        expectation: SnipRecoveryExpectation?
    ) throws -> SnipLibrarySnapshot {
        return try resolveRecovery(id, in: scope, choice: choice)
    }

    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice
    ) throws -> SnipLibrarySnapshot {
        if let pending = recovery.pendingSnips.first(where: { $0.id == id }) {
            try resolve(pending, choice: choice)
            recovery = SnipRecoverySnapshot(
                promotedSnips: recovery.promotedSnips,
                pendingLists: recovery.pendingLists
            )
        } else if let pending = recovery.pendingLists.first(where: { $0.id == id }) {
            try resolve(pending, choice: choice)
            recovery = SnipRecoverySnapshot(
                pendingSnips: recovery.pendingSnips,
                promotedSnips: recovery.promotedSnips
            )
        } else {
            throw SnipLibraryError.recoveryNotFound
        }
        return snapshot(sortedBy: .chronological)
    }

    private func resolve(_ pending: RecoveredSnip, choice: SnipRecoveryChoice) throws {
        guard let index = snips.firstIndex(where: { $0.id == pending.currentSnipID }) else {
            throw SnipLibraryError.recoveryChanged
        }
        switch choice {
        case .keepCurrent:
            break
        case .useRecovered:
            snips[index] = applying(pending.recovered, to: snips[index], fields: pending.conflictingFields)
        case .keepBoth:
            snips.append(pending.recovered)
            recovery = SnipRecoverySnapshot(
                pendingSnips: recovery.pendingSnips,
                promotedSnips: recovery.promotedSnips + [pending.promoted()],
                pendingLists: recovery.pendingLists
            )
        case .editSnip(let edited):
            snips[index] = applying(edited, to: snips[index], fields: pending.conflictingFields)
        case .editList:
            throw SnipLibraryError.invalidRecoveryChoice
        }
    }

    private func resolve(_ pending: RecoveredListEdit, choice: SnipRecoveryChoice) throws {
        guard let index = lists.firstIndex(where: { $0.id == pending.currentListID }) else {
            throw SnipLibraryError.recoveryChanged
        }
        switch choice {
        case .keepCurrent:
            break
        case .useRecovered:
            lists[index] = applying(pending.recovered, to: lists[index], fields: pending.conflictingFields)
        case .editList(let edited):
            lists[index] = applying(edited, to: lists[index], fields: pending.conflictingFields)
        case .keepBoth, .editSnip:
            throw SnipLibraryError.invalidRecoveryChoice
        }
    }

    private func applying(
        _ candidate: Snip,
        to current: Snip,
        fields: Set<RecoveredSnipField>
    ) -> Snip {
        var result = current
        if fields.contains(.text) { result.content = candidate.content }
        if fields.contains(.source) { result.source = candidate.source }
        if fields.contains(.done) { result.isDone = candidate.isDone }
        if fields.contains(.placement) { result.listID = candidate.listID }
        return result
    }

    private func applying(
        _ candidate: SnipList,
        to current: SnipList,
        fields: Set<RecoveredListField>
    ) -> SnipList {
        SnipList(
            id: current.id,
            name: fields.contains(.name) ? candidate.name : current.name,
            systemImage: fields.contains(.icon) ? candidate.systemImage : current.systemImage,
            position: current.position,
            sortKey: current.sortKey
        )
    }
}
#endif

#if DEBUG
@MainActor
func seedListHistoryUITestFixture(in model: IOSAppModel) async {
    guard ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_LIST_HISTORY"] == "1" else { return }
    for name in ["Scale 07", "Scale 08"] {
        _ = await model.createList(name: name)
    }
    if let work = model.lists.first(where: { $0.name == "Work" }) {
        _ = await model.createSnip(content: "Work history note", in: work.id)
    }
}
#endif
