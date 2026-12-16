import CoreTransferable
import SnipSnapCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let snipSnapSnipDrag = UTType(exportedAs: "world.sree.snipsnap.snip-drag", conformingTo: .json)
    static let snipSnapClipboardDrag = UTType(exportedAs: "world.sree.snipsnap.clipboard-drag", conformingTo: .json)
}

/// Clipboard entries dragged within Snip Snap, such as onto a list tab.
struct ClipboardDragPayload: Codable, Equatable, Sendable, Transferable {
    let ids: [UUID]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .snipSnapClipboardDrag)
            .visibility(.ownProcess)
    }
}

struct SnipDragPayload: Codable, Equatable, Sendable, Transferable {
    let ids: [UUID]
    let versions: [UUID: Date]
    let text: String
    let attachmentIDs: [UUID]
    let attachmentURLs: [URL]
    let previewSourceLabel: String
    let previewIsDone: Bool

    init(
        ids: [UUID],
        versions: [UUID: Date] = [:],
        text: String,
        attachmentIDs: [UUID] = [],
        attachmentURLs: [URL] = [],
        previewSourceLabel: String = String(localized: "Snip Snap"),
        previewIsDone: Bool = false
    ) {
        self.ids = ids
        self.versions = versions
        self.text = text
        self.attachmentIDs = attachmentIDs
        self.attachmentURLs = attachmentURLs
        self.previewSourceLabel = previewSourceLabel
        self.previewIsDone = previewIsDone
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .snipSnapSnipDrag)
            .visibility(.ownProcess)
        ProxyRepresentation(exporting: \.text)
    }

    static func make(
        snips: [Snip],
        attachmentURL: ((SnipAttachment) -> URL?)? = nil
    ) -> SnipDragPayload {
        var seenAttachmentIDs: Set<UUID> = []
        let attachments = snips.flatMap(\.attachments).filter {
            seenAttachmentIDs.insert($0.id).inserted
        }
        return SnipDragPayload(
            ids: snips.map(\.id),
            versions: Dictionary(uniqueKeysWithValues: snips.map { ($0.id, $0.updatedAt) }),
            text: snips.count == 1
                ? snips[0].content
                : SnipFormatter.formatInGivenOrder(snips: snips),
            attachmentIDs: attachments.map(\.id),
            attachmentURLs: attachmentURL.map { resolve in
                attachments.compactMap(resolve)
            } ?? [],
            previewSourceLabel: snips.count == 1
                ? snips[0].displaySourceLabel
                : String(localized: "\(snips.count) snips"),
            previewIsDone: snips.allSatisfy(\.isDone)
        )
    }

    var hasRemoteOnlyAttachments: Bool {
        attachmentURLs.count < attachmentIDs.count
    }
}

struct SnipListGroup: Identifiable, Equatable {
    let listID: UUID
    let listName: String
    let snips: [Snip]

    var id: UUID { listID }
}

enum SnipListReorderTarget: Equatable {
    case before(UUID)
    case end

    var beforeID: UUID? {
        switch self {
        case .before(let id): id
        case .end: nil
        }
    }
}

enum SnipListReorderPlan {
    static func target(
        atWindowY windowY: CGFloat,
        orderedIDs: [UUID],
        movingIDs: Set<UUID>,
        rowFrames: [UUID: CGRect],
        rowFrameOffsetY: CGFloat = 0
    ) -> SnipListReorderTarget {
        let candidates = orderedIDs.compactMap { id -> (UUID, CGRect)? in
            guard !movingIDs.contains(id), let frame = rowFrames[id] else { return nil }
            return (id, frame.offsetBy(dx: 0, dy: rowFrameOffsetY))
        }
        .sorted { $0.1.midY > $1.1.midY }
        if let candidate = candidates.first(where: { windowY > $0.1.midY }) {
            return .before(candidate.0)
        }
        return .end
    }

    static func orderedIDs(
        from originalIDs: [UUID],
        movingIDs: [UUID],
        target: SnipListReorderTarget
    ) -> [UUID]? {
        let orderedMovingIDs = movingIDs.filter(originalIDs.contains)
        guard orderedMovingIDs.count == movingIDs.count else { return nil }
        let movingSet = Set(orderedMovingIDs)
        var result = originalIDs.filter { !movingSet.contains($0) }
        let destination = target.beforeID.flatMap(result.firstIndex(of:)) ?? result.endIndex
        result.insert(contentsOf: orderedMovingIDs, at: destination)
        return result
    }
}

/// The list's view of one snip drag, from its native session's start until
/// the drop lands. Every event names its session, so a late callback from an
/// earlier drag of the same snips cannot change a newer drag.
@MainActor
struct SnipListDrag {
    struct Move: Equatable {
        let ids: [UUID]
        let listID: UUID
        let beforeID: UUID?
    }

    enum Change: Equatable {
        case none
        case pendingOrderCleared
        case pendingOrderChanged
    }

    enum Ending: Equatable {
        case cleared
        case clearedAfterExternalCopy(SnipDragPayload)
        case committing(Move, pendingOrderChanged: Bool)
        case settling
    }

    private struct Session {
        let token: PanelDragSessionToken
        let payload: SnipDragPayload
        let listID: UUID
    }

    /// The list as it was when the drag began.
    private struct Reorder {
        let originalOrder: [UUID]
        let rowFrames: [UUID: CGRect]
        let scrollOffsetY: CGFloat
    }

    private enum Phase {
        case idle
        case dragging(Session, Reorder?, pendingOrder: [UUID]?)
        /// The drop reordered the list; the move has not landed yet.
        case committing(Session, pendingOrder: [UUID])
        /// The snips left through a move; the row stays hidden briefly.
        case settling(Session, pendingOrder: [UUID]?)

        var session: Session? {
            switch self {
            case .idle: nil
            case .dragging(let session, _, _),
                 .committing(let session, _),
                 .settling(let session, _):
                session
            }
        }

        var pendingOrder: [UUID]? {
            switch self {
            case .idle: nil
            case .dragging(_, _, let order), .settling(_, let order): order
            case .committing(_, let order): order
            }
        }
    }

    private var phase = Phase.idle

    func isShowingGap(for snipID: UUID) -> Bool {
        phase.session?.payload.ids.contains(snipID) == true
    }

    func pendingOrder(in listID: UUID) -> [UUID]? {
        phase.session?.listID == listID ? phase.pendingOrder : nil
    }

    /// Pass `reorderingFrom` only when the list can be reordered.
    mutating func begin(
        _ token: PanelDragSessionToken,
        payload: SnipDragPayload,
        listID: UUID,
        reorderingFrom orderedIDs: [UUID]?,
        geometry: SnipListReorderGeometry
    ) {
        // A committed order stays on screen until its move lands.
        let carriedOrder = phase.session?.listID == listID ? phase.pendingOrder : nil
        phase = .dragging(
            Session(token: token, payload: payload, listID: listID),
            orderedIDs.map {
                Reorder(
                    originalOrder: $0,
                    rowFrames: geometry.rowFrames,
                    scrollOffsetY: geometry.scrollOffsetY
                )
            },
            pendingOrder: carriedOrder
        )
    }

    mutating func move(
        _ token: PanelDragSessionToken,
        to point: CGPoint,
        geometry: SnipListReorderGeometry
    ) -> Change {
        guard case .dragging(let session, let reorder?, let pendingOrder) = phase,
              session.token == token else { return .none }
        guard geometry.listFrame.contains(point) else {
            guard pendingOrder != nil else { return .none }
            phase = .dragging(session, reorder, pendingOrder: nil)
            return .pendingOrderCleared
        }
        let target = Self.target(at: point, session: session, reorder: reorder, geometry: geometry)
        guard let reorderedIDs = SnipListReorderPlan.orderedIDs(
            from: reorder.originalOrder,
            movingIDs: session.payload.ids,
            target: target
        ), reorderedIDs != pendingOrder else { return .none }
        phase = .dragging(session, reorder, pendingOrder: reorderedIDs)
        return .pendingOrderChanged
    }

    mutating func end(
        _ token: PanelDragSessionToken,
        outcome: PanelDragSessionOutcome,
        at point: CGPoint,
        geometry: SnipListReorderGeometry
    ) -> Ending? {
        guard case .dragging(let session, let reorder, let pendingOrder) = phase,
              session.token == token else { return nil }
        if let reorder, geometry.listFrame.contains(point) {
            let target = Self.target(at: point, session: session, reorder: reorder, geometry: geometry)
            guard let reorderedIDs = SnipListReorderPlan.orderedIDs(
                from: reorder.originalOrder,
                movingIDs: session.payload.ids,
                target: target
            ), reorderedIDs != reorder.originalOrder else {
                phase = .idle
                return .cleared
            }
            phase = .committing(session, pendingOrder: reorderedIDs)
            return .committing(
                Move(ids: session.payload.ids, listID: session.listID, beforeID: target.beforeID),
                pendingOrderChanged: reorderedIDs != pendingOrder
            )
        }
        switch outcome {
        case .copy:
            phase = .idle
            return .clearedAfterExternalCopy(session.payload)
        case .cancelled:
            phase = .idle
            return .cleared
        case .move:
            phase = .settling(session, pendingOrder: pendingOrder)
            return .settling
        }
    }

    /// Returns whether the drag cleared.
    mutating func finishCommit(_ token: PanelDragSessionToken) -> Bool {
        guard case .committing(let session, _) = phase, session.token == token else { return false }
        phase = .idle
        return true
    }

    /// Returns whether the drag cleared.
    mutating func finishSettle(_ token: PanelDragSessionToken) -> Bool {
        guard case .settling(let session, _) = phase, session.token == token else { return false }
        phase = .idle
        return true
    }

    private static func target(
        at point: CGPoint,
        session: Session,
        reorder: Reorder,
        geometry: SnipListReorderGeometry
    ) -> SnipListReorderTarget {
        SnipListReorderPlan.target(
            atWindowY: point.y,
            orderedIDs: reorder.originalOrder,
            movingIDs: Set(session.payload.ids),
            rowFrames: reorder.rowFrames.isEmpty ? geometry.rowFrames : reorder.rowFrames,
            rowFrameOffsetY: geometry.scrollOffsetY - reorder.scrollOffsetY
        )
    }
}

enum AddedSnipRevealDestination: Equatable {
    case scrollViewTop
}

struct AddedSnipRevealState {
    private var pendingID: UUID?

    mutating func record(
        snipID: UUID?,
        wasAtTop: Bool,
        isVisibleInModel: Bool,
        visibleIDs: [UUID]
    ) -> AddedSnipRevealDestination? {
        guard wasAtTop, let snipID, isVisibleInModel else {
            pendingID = nil
            return nil
        }
        pendingID = snipID
        return nextDestination(visibleIDs: visibleIDs)
    }

    mutating func nextDestination(
        visibleIDs: [UUID]
    ) -> AddedSnipRevealDestination? {
        guard let pendingID, visibleIDs.contains(pendingID) else { return nil }
        self.pendingID = nil
        return .scrollViewTop
    }
}

struct SnipListSnapshot {
    let groups: [SnipListGroup]
    let orderedVisibleIDs: [UUID]

    private let selection: Set<UUID>
    private let selectedPayload: SnipDragPayload?

    init(
        visibleSnips: [Snip],
        allSnips: [Snip],
        lists: [SnipList],
        selection: Set<UUID>,
        keepsEmptyListID: UUID? = nil,
        attachmentURL: ((SnipAttachment) -> URL?)? = nil
    ) {
        groups = Self.groups(
            for: visibleSnips,
            lists: lists,
            keepsEmptyListID: keepsEmptyListID
        )
        orderedVisibleIDs = groups.flatMap { $0.snips.map(\.id) }
        self.selection = selection
        self.attachmentURL = attachmentURL

        let selected = allSnips.filter { selection.contains($0.id) }
        let selectedSnips = Self.groups(
            for: selected,
            lists: lists
        ).flatMap(\.snips)
        selectedPayload = selectedSnips.isEmpty
            ? nil
            : SnipDragPayload.make(snips: selectedSnips, attachmentURL: attachmentURL)
    }

    func dragPayload(for snip: Snip) -> SnipDragPayload {
        if selection.contains(snip.id), let selectedPayload {
            return selectedPayload
        }
        return SnipDragPayload.make(snips: [snip], attachmentURL: attachmentURL)
    }

    private let attachmentURL: ((SnipAttachment) -> URL?)?

    private static func groups(
        for snips: [Snip],
        lists: [SnipList],
        keepsEmptyListID: UUID? = nil
    ) -> [SnipListGroup] {
        let grouped = Dictionary(grouping: snips, by: \.listID)
        return lists.compactMap { list in
            let snips = grouped[list.id] ?? []
            guard !snips.isEmpty || list.id == keepsEmptyListID else { return nil }
            return SnipListGroup(listID: list.id, listName: list.displayName, snips: snips)
        }
    }
}

/// Selection for list rows and Clipboard rows. It keeps the order rows were
/// selected in, so Paste in Order follows click order, or list order for a range.
enum SnipSelection {
    struct Modifiers: OptionSet {
        let rawValue: Int

        static let command = Modifiers(rawValue: 1 << 0)
        static let shift = Modifiers(rawValue: 1 << 1)

        init(rawValue: Int) { self.rawValue = rawValue }

        init(_ flags: NSEvent.ModifierFlags) {
            var modifiers: Modifiers = []
            if flags.contains(.command) { modifiers.insert(.command) }
            if flags.contains(.shift) { modifiers.insert(.shift) }
            self = modifiers
        }
    }

    struct Update: Equatable {
        /// Selected IDs in the order they were selected.
        let order: [UUID]
        let anchor: UUID?
        let focus: UUID?

        static let empty = Update(order: [], anchor: nil, focus: nil)

        init(order: [UUID], anchor: UUID?, focus: UUID?) {
            var seen = Set<UUID>()
            self.order = order.filter { seen.insert($0).inserted }
            self.anchor = anchor
            self.focus = focus
        }

        /// Selects one row.
        init(only id: UUID) {
            self.init(order: [id], anchor: id, focus: id)
        }

        var selection: Set<UUID> { Set(order) }
        var isEmpty: Bool { order.isEmpty }

        /// Drops rows that are no longer shown, keeping the order of the rest.
        func keeping(_ orderedIDs: [UUID]) -> Update {
            let visible = Set(orderedIDs)
            let order = order.filter(visible.contains)
            let kept = Set(order)
            let anchor = anchor.flatMap { kept.contains($0) ? $0 : nil } ?? orderedIDs.first(where: kept.contains)
            let focus = focus.flatMap { kept.contains($0) ? $0 : nil } ?? anchor
            return Update(order: order, anchor: anchor, focus: focus)
        }
    }

    static func click(
        _ id: UUID,
        orderedIDs: [UUID],
        current: Update,
        modifiers: Modifiers
    ) -> Update {
        guard orderedIDs.contains(id) else { return current }

        if modifiers.contains(.shift) {
            guard let rangeAnchor = validAnchor(current.anchor, selection: current.selection, in: orderedIDs) else {
                return Update(only: id)
            }
            let range = ids(from: rangeAnchor, through: id, in: orderedIDs)
            return Update(
                order: modifiers.contains(.command) ? current.order + range : range,
                anchor: rangeAnchor,
                focus: id
            )
        }

        if modifiers.contains(.command) {
            var order = current.order
            if let index = order.firstIndex(of: id) {
                order.remove(at: index)
            } else {
                order.append(id)
            }
            let selected = Set(order)
            let fallback = validAnchor(nil, selection: selected, in: orderedIDs)
            return Update(
                order: order,
                anchor: selected.contains(id) ? id : fallback,
                focus: selected.contains(id) ? id : fallback
            )
        }

        return Update(only: id)
    }

    static func move(
        by offset: Int,
        orderedIDs: [UUID],
        current: Update,
        extending: Bool
    ) -> Update {
        guard !orderedIDs.isEmpty, offset != 0 else { return current }
        let selection = current.selection
        let focused = current.focus.flatMap {
            selection.contains($0) && orderedIDs.contains($0) ? $0 : nil
        } ?? orderedIDs.first(where: selection.contains)
        let destinationIndex: Int
        if let index = focused.flatMap(orderedIDs.firstIndex) {
            destinationIndex = min(max(index + offset, 0), orderedIDs.count - 1)
        } else {
            destinationIndex = offset > 0 ? 0 : orderedIDs.count - 1
        }
        let destination = orderedIDs[destinationIndex]

        guard extending else { return Update(only: destination) }

        let rangeAnchor = validAnchor(current.anchor, selection: selection, in: orderedIDs) ?? destination
        return Update(
            order: ids(from: rangeAnchor, through: destination, in: orderedIDs),
            anchor: rangeAnchor,
            focus: destination
        )
    }

    static func all(_ orderedIDs: [UUID]) -> Update {
        Update(order: orderedIDs, anchor: orderedIDs.first, focus: orderedIDs.last)
    }

    private static func validAnchor(
        _ anchor: UUID?,
        selection: Set<UUID>,
        in orderedIDs: [UUID]
    ) -> UUID? {
        if let anchor, selection.contains(anchor), orderedIDs.contains(anchor) {
            return anchor
        }
        return orderedIDs.first(where: selection.contains)
    }

    /// A range in list order, whichever way it was made.
    private static func ids(
        from anchor: UUID,
        through focus: UUID,
        in orderedIDs: [UUID]
    ) -> [UUID] {
        guard let anchorIndex = orderedIDs.firstIndex(of: anchor),
              let focusIndex = orderedIDs.firstIndex(of: focus) else { return [] }
        return Array(orderedIDs[min(anchorIndex, focusIndex)...max(anchorIndex, focusIndex)])
    }
}
