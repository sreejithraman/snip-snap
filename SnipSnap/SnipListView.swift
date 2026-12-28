import AppKit
import SnipSnapCore
import SwiftUI


enum PanelFocusTarget: Hashable {
    case list(PanelListScope)
    case clipboard
    case search
    case inlineEntry
}

private enum SnipListScrollTarget {
    case top
}

private enum SnipListRow: Identifiable {
    private static let doneHeaderID = UUID()
    private static let doneFooterID = UUID()

    case snip(Snip)
    case doneHeader(SnipDoneSection)
    case doneFooter(SnipDoneSection)

    /// A snip keeps its own ID, which is how the list scrolls to a row it hasn't built yet.
    var id: UUID {
        switch self {
        case .snip(let snip): snip.id
        case .doneHeader: Self.doneHeaderID
        case .doneFooter: Self.doneFooterID
        }
    }

    /// Splits by status, not position: a drag preview may order a Done row above open ones.
    static func rows(_ snips: [Snip], doneSection: SnipDoneSection?) -> [SnipListRow] {
        guard let doneSection else { return snips.map(SnipListRow.snip) }
        return snips.filter { !$0.isDone }.map(SnipListRow.snip)
            + [.doneHeader(doneSection)]
            + snips.filter(\.isDone).map(SnipListRow.snip)
            + (doneSection.hiddenCount > 0 ? [.doneFooter(doneSection)] : [])
    }
}

struct SnipListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: AppModel
    let displayedListID: UUID
    let scope: PanelListScope
    let isInteractive: Bool
    let dragSessionController: PanelDragSessionController
    @ObservedObject var commandNumberPicker: CommandNumberPicker
    @FocusState.Binding var focusedTarget: PanelFocusTarget?
    let moveSelectionToNewList: (Set<UUID>) -> Void
    let requestFileImport: (UUID) -> Void
    let captureScreenAreaForEdit: (@escaping @MainActor (URL?) -> Void) -> Void
    let bottomContentInset: CGFloat
    let clipboardEntries: [ClipboardEntry]
    let clipboardFilePreviewRevision: Int
    let clipboardDestination: ClipboardDestination
    let canPasteClipboard: Bool
    let panelUse: PanelUseState
    let chord: (AppShortcutAction) -> ShortcutKeyChord
    /// Builds a Clipboard row's menu in Search.
    let clipboardEntryMenu: ([ClipboardEntry], ColorScheme) -> ClipboardEntryMenu
    let onClipboardCommand: (PanelRowCommand, ClipboardEntry) -> Void
    let onClipboardUse: (ClipboardAction, ClipboardEntry) -> Void
    let onDeliverSnips: (ClipboardAction, [Snip]) -> Void
    let onDeliverInOrder: ([Snip]) -> Void
    let onPreviewClipboardEntry: (UUID) -> Void
    let onPreviewAttachments: ([URL], URL) -> Void
    let onRemovePreviewURL: (URL) -> Void
    let onInlineEditEnd: () -> Void

    @State private var contextMenuSelection: Set<UUID>?
    @State private var hasScrolledFromTop = false
    @State private var addedSnipRevealState = AddedSnipRevealState()
    @State private var drag = SnipListDrag()
    @State private var commandNumberOwner = CommandNumberOwner()
    @StateObject private var cardInteractionController = PanelCardInteractionController()
    @StateObject private var reorderGeometry = SnipListReorderGeometry()

    private var orderedSnipIDs: [UUID] {
        model.filteredSnips(in: displayedListID).map(\.id)
    }

    private var displayedList: SnipList {
        model.displayedLists.first(where: { $0.id == displayedListID }) ?? .inbox
    }

    private var snipCommands: SnipCommandDispatcher {
        SnipCommandDispatcher(model: model)
    }

    var body: some View {
        let snapshot = model.snipListSnapshot(in: displayedListID)
        let showsSearchLists = model.hasActiveQuery
        let showsActiveListHeader = !showsSearchLists
            && (clipboardEntries.isEmpty || !snapshot.orderedVisibleIDs.isEmpty)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(
                    alignment: .leading,
                    spacing: 0,
                    pinnedViews: [.sectionHeaders]
                ) {
                    Color.clear
                        .frame(height: 0)
                        .id(SnipListScrollTarget.top)
                    if showsSearchLists {
                        ForEach(snapshot.groups) { group in
                            Section {
                                sectionContentTopSpacer
                                ForEach(group.snips) { snip in
                                    reorderableSnipCard(
                                        snip,
                                        snapshot: snapshot,
                                        listID: group.listID,
                                        snips: group.snips
                                    )
                                }
                            } header: {
                                listSectionHeader(group.listName)
                            }
                        }
                    } else if showsActiveListHeader {
                        let displayedSnips = displayedSnips(in: snapshot)
                        let doneSection = model.doneSection(in: displayedListID)
                        Section {
                            sectionContentTopSpacer
                            // One loop keeps a snip's row when it moves in or out of the Done section.
                            // With a loop per section, the lazy stack kept the old row and its actions.
                            ForEach(SnipListRow.rows(displayedSnips, doneSection: doneSection)) { row in
                                switch row {
                                case .snip(let snip):
                                    reorderableSnipCard(
                                        snip,
                                        snapshot: snapshot,
                                        listID: displayedListID,
                                        snips: displayedSnips
                                    )
                                case .doneHeader(let doneSection):
                                    MacDoneSectionHeader(section: doneSection) {
                                        animateIfAllowed(.snappy(duration: 0.18)) {
                                            model.setDoneSectionCollapsed(!doneSection.isCollapsed, in: displayedListID)
                                        }
                                    }
                                    .disabled(model.editingID != nil)
                                case .doneFooter(let doneSection):
                                    MacDoneSectionFooter(section: doneSection, tint: displayedList.accent.controlTint) {
                                        animateIfAllowed(.snappy(duration: 0.18)) {
                                            model.revealHiddenDone(in: displayedListID)
                                        }
                                    }
                                }
                            }
                        } header: {
                            listSectionHeader(displayedList.displayName, style: .page(displayedList.accent.titleColor))
                        }
                    }
                    if !clipboardEntries.isEmpty {
                        Section {
                            sectionContentTopSpacer
                            ForEach(clipboardEntries) { entry in
                                clipboardEntryRow(entry)
                            }
                        } header: {
                            listSectionHeader(String(localized: "Clipboard history"))
                        }
                    }
                    bottomSpacer
                }
            }
            .contentMargins(0, for: .scrollContent)
            .background {
                SnipListWindowFrameReader { frame, _ in
                    reorderGeometry.listFrame = frame
                    commandNumberPicker.setViewport(frame, owner: commandNumberOwner)
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
                    > PanelGeometryChange.minimumMeaningfulChange
            } action: { _, hasScrolled in
                hasScrolledFromTop = hasScrolled
            }
            .onChange(of: model.sortMode) {
                if let selectedID = orderedSnipIDs.first(where: model.selection.contains) {
                    animateIfAllowed(.snappy(duration: 0.18)) {
                        proxy.scrollTo(selectedID, anchor: .center)
                    }
                }
            }
            .onChange(of: model.latestAddedSnipID) { _, snipID in
                let isVisibleInModel = snipID.map { addedID in
                    model.filteredSnips(in: displayedListID).contains(where: { $0.id == addedID })
                } ?? false
                if let destination = addedSnipRevealState.record(
                    snipID: snipID,
                    wasAtTop: !hasScrolledFromTop,
                    isVisibleInModel: isVisibleInModel,
                    visibleIDs: snapshot.orderedVisibleIDs
                ) {
                    revealAddedSnip(
                        at: destination,
                        proxy: proxy
                    )
                }
            }
            .onChange(of: snapshot.orderedVisibleIDs) { _, visibleIDs in
                if let destination = addedSnipRevealState.nextDestination(
                    visibleIDs: visibleIDs
                ) {
                    revealAddedSnip(
                        at: destination,
                        proxy: proxy
                    )
                }
            }
            .onChange(of: model.editingID, initial: true) { _, editingID in
                guard let editingID,
                      snapshot.orderedVisibleIDs.contains(editingID) else { return }
                Task { @MainActor in
                    await Task.yield()
                    animateIfAllowed(.snappy(duration: 0.18)) {
                        proxy.scrollTo(editingID, anchor: .center)
                    }
                    try? await Task.sleep(for: .milliseconds(220))
                    proxy.scrollTo(editingID, anchor: .center)
                }
            }
            .overlay(alignment: .topLeading) {
                if isInteractive {
                    selectionFocusTarget(proxy: proxy)
                }
            }
            .panelBlankDragOverlay()
        }
        .onAppear {
            guard isInteractive else { return }
            model.reconcileSelection()
            updateCommandNumbers(snapshot)
        }
        .onChange(of: isInteractive) { _, isInteractive in
            guard isInteractive else { return }
            model.reconcileSelection()
            updateCommandNumbers(snapshot)
            Task { @MainActor in
                await Task.yield()
                if scope == .page, !model.isShowingClipboard,
                   !model.isSearchExpanded,
                   model.activeListID == displayedListID,
                   model.editingID == nil,
                   focusedTarget != .inlineEntry {
                    focusedTarget = .list(scope)
                }
            }
        }
        .onChange(of: snapshot.orderedVisibleIDs) { _, _ in
            guard isInteractive else { return }
            updateCommandNumbers(snapshot)
        }
        .onChange(of: clipboardEntries.map(\.id)) { _, _ in
            guard isInteractive else { return }
            updateCommandNumbers(snapshot)
        }
        .onDisappear {
            commandNumberPicker.releaseOwner(commandNumberOwner)
        }
        .background {
            PanelCardInteractionHost(
                controller: cardInteractionController,
                onClickAway: { [model] in
                    guard isInteractive else { return }
                    model.applySelection(.empty)
                }
            )
        }
    }

    private func revealAddedSnip(
        at destination: AddedSnipRevealDestination,
        proxy: ScrollViewProxy
    ) {
        Task { @MainActor in
            await Task.yield()
            animateIfAllowed(.snappy(duration: 0.18)) {
                switch destination {
                case .scrollViewTop:
                    proxy.scrollTo(SnipListScrollTarget.top, anchor: .top)
                }
            }
        }
    }

    private var bottomSpacer: some View {
        PanelDragRegion()
            .frame(maxWidth: .infinity)
            .frame(
                height: PanelOverlayLayout.listBottomPadding(
                    composerHeight: bottomContentInset
                )
            )
    }

    private var sectionContentTopSpacer: some View {
        Color.clear
            .frame(
                height: PanelListMetrics.verticalContentInset
                    + PanelListMetrics.rowSpacing / 2
            )
    }

    private func listSectionHeader(_ title: String, style: PanelListHeaderStyle = .section) -> some View {
        PanelListHeader(title, style: style, hasScrolledFromTop: hasScrolledFromTop)
            .background {
                PanelDragBlockingRegion(
                    controller: dragSessionController
                )
            }
    }

    private func reorderableSnipCard(
        _ snip: Snip,
        snapshot: SnipListSnapshot,
        listID: UUID,
        snips: [Snip]
    ) -> some View {
        let payload = snapshot.dragPayload(for: snip)
        return snipCard(snip, snapshot: snapshot)
                .opacity(drag.isShowingGap(for: snip.id) ? 0 : 1)
                .background {
                    if model.editingID != snip.id {
                        PanelDragSourceRegion(
                            controller: dragSessionController,
                            regionID: .snip(snip.id),
                            adapter: snipDragAdapter(
                                payload: payload,
                                source: snip,
                                listID: listID,
                                snips: snips
                            )
                        )
                    }
                }
                .panelListRowLayout()
                .id(snip.id)
                .background {
                    SnipListWindowFrameReader { frame, scrollOffsetY in
                        reorderGeometry.rowFrames[snip.id] = frame
                        reorderGeometry.scrollOffsetY = scrollOffsetY
                        commandNumberPicker.setRowFrame(
                            .snip(snip.id),
                            frame: frame,
                            owner: commandNumberOwner
                        )
                    }
                }
                .onDisappear {
                    reorderGeometry.rowFrames[snip.id] = nil
                    commandNumberPicker.setRowFrame(
                        .snip(snip.id),
                        frame: nil,
                        owner: commandNumberOwner
                    )
                }
    }

    private var useSource: PanelUseSource {
        PanelUseSource(use: panelUse, destination: clipboardDestination, canPaste: canPasteClipboard)
    }

    private var pasteTitle: String? {
        let app = clipboardDestination.application
        return canPasteClipboard && app?.isTerminated == false
            ? ClipboardPasteTargetReader<EmptyView>.pasteTitle(for: app) : nil
    }

    /// Clipboard rows in Search: the same row, menu and leading control as in Clipboard.
    private func clipboardEntryRow(_ entry: ClipboardEntry) -> some View {
        let history = model.clipboardHistory
        return ClipboardEntryRow(
            entry: history.resolvedEntry(entry),
            dragSessionController: dragSessionController,
            commandNumber: commandNumberPicker.displayedNumber(for: .clipboardEntry(entry.id)),
            onPickCommandNumber: {
                commandNumberPicker.pick(.clipboardEntry(entry.id))
            },
            copiedPulse: model.clipboardCopyPulse,
            onPreviewAttachments: onPreviewAttachments,
            filePreviewRevision: clipboardFilePreviewRevision,
            syncStatus: history.status(for: entry),
            retrySync: { Task { await history.syncNow() } },
            useSource: useSource,
            interaction: cardInteractionController,
            contextMenu: PanelCardContextMenu(
                makeMenu: {
                    clipboardEntryMenu([entry], colorScheme).makeMenu { onClipboardCommand($0, entry) }
                },
                onOpen: {},
                onClose: {}
            ),
            onSelect: { true },
            onOpen: { onClipboardCommand(.preview, entry) },
            onUse: { onClipboardUse($0, entry) },
            onDraggedOut: { _ = model.placeOnClipboard(.clipboardEntry(entry), feedback: .silent) },
            perform: { onClipboardCommand($0, entry) }
        )
        .background {
            SnipListWindowFrameReader { frame, _ in
                commandNumberPicker.setRowFrame(
                    .clipboardEntry(entry.id),
                    frame: frame,
                    owner: commandNumberOwner
                )
            }
        }
        .onDisappear {
            commandNumberPicker.setRowFrame(
                .clipboardEntry(entry.id),
                frame: nil,
                owner: commandNumberOwner
            )
        }
        .panelListRowLayout()
    }

    private func snipDragAdapter(
        payload: SnipDragPayload,
        source: Snip,
        listID: UUID,
        snips: [Snip]
    ) -> PanelDragSessionAdapter {
        .exporting(
            makeExport: { SnipDragExportPackage(payload: payload) },
            previewImage: { export, context in
                SnipDragPreview(payload: export.payload, source: source).image(in: context)
            },
            canBegin: { !payload.hasRemoteOnlyAttachments },
            onBlocked: {
                Task { @MainActor in
                    _ = await model.prepareAttachmentsForExternalDrag(
                        snipIDs: payload.ids
                    )
                }
            },
            callbacks: PanelDragSessionCallbacks(
                onBegan: { token in
                    drag.begin(
                        token,
                        payload: payload,
                        listID: listID,
                        reorderingFrom: model.editingID == nil && model.canReorder(ids: Set(payload.ids))
                            ? snips.map(\.id) : nil,
                        geometry: reorderGeometry
                    )
                },
                onMoved: updateDrag,
                onEnded: endDrag
            )
        )
    }

    private func updateDrag(_ token: PanelDragSessionToken, at location: CGPoint) {
        var next = drag
        switch next.move(token, to: location, geometry: reorderGeometry) {
        case .none:
            return
        case .pendingOrderCleared:
            drag = next
        case .pendingOrderChanged:
            animateIfAllowed(.easeOut(duration: 0.12)) {
                drag = next
            }
        }
    }

    private func endDrag(
        _ token: PanelDragSessionToken,
        outcome: PanelDragSessionOutcome,
        at location: CGPoint
    ) {
        var next = drag
        guard let ending = next.end(
            token,
            outcome: outcome,
            at: location,
            geometry: reorderGeometry
        ) else { return }
        switch ending {
        case .cleared:
            clearDrag(to: next)
        case .clearedAfterExternalCopy(let payload):
            model.setDoneAfterExternalDrop(versions: payload.versions)
            let placed = payload.ids.compactMap { id in
                model.snips.first { $0.id == id }
            }
            _ = model.placeOnClipboard(.snips(placed), feedback: .silent)
            clearDrag(to: next)
        case .committing(let move, let pendingOrderChanged):
            if pendingOrderChanged {
                animateIfAllowed(.easeOut(duration: 0.12)) {
                    drag = next
                }
            } else {
                drag = next
            }
            model.runLibraryTask {
                _ = await model.move(
                    ids: move.ids,
                    to: move.listID,
                    before: move.beforeID
                )
                var landed = drag
                guard landed.finishCommit(token) else { return }
                clearDrag(to: landed)
            }
        case .settling:
            drag = next
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                var settled = drag
                guard settled.finishSettle(token) else { return }
                clearDrag(to: settled)
            }
        }
    }

    private func clearDrag(to cleared: SnipListDrag) {
        animateIfAllowed(.snappy(duration: 0.12)) {
            drag = cleared
        }
    }

    private func animateIfAllowed(
        _ animation: Animation,
        changes: () -> Void
    ) {
        if reduceMotion {
            changes()
        } else {
            withAnimation(animation, changes)
        }
    }

    private func updateCommandNumbers(_ snapshot: SnipListSnapshot) {
        let snipIDs = snapshot.groups.count > 1
            ? snapshot.orderedVisibleIDs
            : displayedSnips(in: snapshot).map(\.id)
        let targets = snipIDs.map(CommandNumberTarget.snip)
            + clipboardEntries.map { .clipboardEntry($0.id) }
        commandNumberPicker.setOrderedTargets(targets, owner: commandNumberOwner, scope: scope)
    }

    private func displayedSnips(in snapshot: SnipListSnapshot) -> [Snip] {
        guard snapshot.groups.count == 1, let group = snapshot.groups.first else {
            return snapshot.groups.flatMap(\.snips)
        }
        return orderedSnips(in: group)
    }

    private func orderedSnips(in group: SnipListGroup) -> [Snip] {
        guard let pendingOrder = drag.pendingOrder(in: group.listID),
              Set(pendingOrder) == Set(group.snips.map(\.id)) else {
            return group.snips
        }
        let snipsByID = Dictionary(uniqueKeysWithValues: group.snips.map { ($0.id, $0) })
        return pendingOrder.compactMap { snipsByID[$0] }
    }

    private func selectionFocusTarget(proxy: ScrollViewProxy) -> some View {
        Color.clear
            .frame(width: 1, height: 1)
            .focusable()
            .focusEffectDisabled()
            .focused($focusedTarget, equals: .list(scope))
            .accessibilityHidden(true)
            .background {
                PanelListKeyTarget(slot: scope == .search ? \.searchKeyTarget : \.listKeyTarget) { event in
                    handleSelectionKey(event, proxy: proxy)
                }
            }
            .onKeyPress(phases: .down) { press in
                commandNumberPicker.handleKeyPress(press)
            }
    }

    private func handleSelectionKey(_ event: NSEvent, proxy: ScrollViewProxy) -> Bool {
        let isVisible = scope == .search
            ? model.hasActiveQuery
            : !model.isSearchExpanded && !model.isShowingClipboard
        guard isVisible, focusedTarget == .list(scope),
              model.editingID == nil,
              model.activeListID == displayedListID else {
            return false
        }
        // Dispatch from AppKit before SwiftUI enters its key update. Space and Delete
        // stay with the Snips menu, which shows them.
        guard let key = PanelRowKey(
            code: event.keyCode, modifiers: event.modifierFlags,
            characters: event.charactersIgnoringModifiers,
            use: panelUse.setting, mergeChord: chord(.merge)
        ) else { return false }
        let selected = model.selectedSnips
        switch key {
        case .move(let offset):
            moveSelection(by: offset, extending: false, proxy: proxy)
        case .extend(let offset):
            moveSelection(by: offset, extending: true, proxy: proxy)
        case .selectAll:
            if !event.isARepeat { selectAllVisible() }
        case .use(let action):
            // Snips have no formatting to drop, so Option-Shift-Return isn't theirs.
            guard !action.usesPlainText else { return false }
            if !event.isARepeat, !selected.isEmpty { onDeliverSnips(action, selected) }
        case .copy:
            if !event.isARepeat, !selected.isEmpty { onDeliverSnips(.copy, selected) }
        case .inOrder:
            if !event.isARepeat, selected.count > 1 { deliverInOrder(model.selection) }
        case .togglePin:
            if !event.isARepeat, !selected.isEmpty { perform(.togglePin(isPinned: false), on: model.selection) }
        case .edit:
            if !event.isARepeat, selected.count == 1 { perform(.edit, on: model.selection) }
        case .delete:
            if !event.isARepeat, !selected.isEmpty { perform(.delete, on: model.selection) }
        case .merge:
            guard SnipCommand.merge.isAvailable(for: selected.count) else { return false }
            if !event.isARepeat { perform(.merge, on: model.selection) }
        case .preview, .cancel:
            return false
        }
        return true
    }

    private func snipCard(_ snip: Snip, snapshot: SnipListSnapshot) -> some View {
        let isEditing = model.editingID == snip.id
        let session = isEditing ? model.inlineEditSessionID : nil
        return SnipCardRow(
            snip: snip,
            appearance: (model.lists.first { $0.id == snip.listID } ?? .inbox).accent,
            isRecovered: model.isRecoveredSnip(snip.id),
            isSelected: (contextMenuSelection ?? model.selection).contains(snip.id),
            isEditing: isEditing,
            commandNumber: commandNumberPicker.displayedNumber(for: .snip(snip.id)),
            onPickCommandNumber: { commandNumberPicker.pick(.snip(snip.id)) },
            editAttachments: isEditing ? model.inlineEditAttachments : [],
            isSaving: isEditing && model.isSavingInlineEdit,
            attachmentURL: model.attachmentURL,
            onPreviewSavedAttachments: previewSavedAttachments,
            onPreviewLocalAttachments: onPreviewAttachments,
            onRemovePreviewURL: onRemovePreviewURL,
            onAddEditAttachments: { urls in
                guard let session else { return }
                model.addInlineEditAttachments(urls, to: session)
            },
            onRemoveEditAttachment: { url in
                guard let session else { return }
                model.removeInlineEditAttachment(url, from: session)
            },
            onSelect: { select(snip.id) },
            onSelectForExpansion: { isPointerClick in
                if isPointerClick {
                    // Single-click recognition waits for a possible double click.
                    // Keep the modifiers captured at mouse-down during that delay.
                    let modifiers = selectionModifiers(for: snip.id)
                    model.selectSnip(snip.id, modifiers: modifiers)
                    focusedTarget = .list(scope)
                    return modifiers.isEmpty
                }
                selectExclusively(snip.id)
                return true
            },
            onOpen: { edit(snip.id) },
            useSource: useSource,
            onToggleDone: { action in
                // Checking off copies or pastes, as the setting says. Unchecking only unchecks.
                if snip.isDone || snip.isPinned {
                    model.toggleDone(id: snip.id)
                } else {
                    onDeliverSnips(action, [snip])
                }
            },
            onCopy: { action in
                selectExclusively(snip.id)
                guard !action.pastes else {
                    onDeliverSnips(action, [snip])
                    return false
                }
                return await model.copySnipsAndMarkDoneNow([snip])
            },
            onChooseFiles: {
                guard let session else { return }
                requestFileImport(session)
            },
            onCaptureScreenArea: captureScreenAreaForEdit,
            onCancelEdit: {
                model.cancelEditing()
                onInlineEditEnd()
            },
            onSaveEdit: { text in
                guard let session,
                      await model.saveInlineEdit(content: text, in: session) else { return false }
                onInlineEditEnd()
                return true
            },
            onEditError: { model.presentError($0, operation: "composer.paste_stage") }
        )
        .overlay {
            PanelCardInteractionRegion(
                controller: cardInteractionController,
                id: snip.id,
                contextMenu: model.editingID == snip.id ? nil : PanelCardContextMenu(
                    makeMenu: { makeSelectionMenu(for: contextSelection(for: snip.id)) },
                    onOpen: {
                        contextMenuSelection = contextSelection(for: snip.id)
                    },
                    onClose: { contextMenuSelection = nil }
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityAddTraits(model.selection.contains(snip.id) ? .isSelected : [])
        .accessibilityAction(named: "Select") {
            selectExclusively(snip.id)
        }
        .accessibilityAction(named: SnipCommand.copy.title) {
            snipCommands.perform(.copy, on: [snip.id])
        }
        .accessibilityAction(named: SnipCommand.edit.title) {
            edit(snip.id)
        }
        .accessibilityActions {
            if model.editingID != snip.id {
                Button(snip.isPinned ? "Unpin" : "Pin") {
                    Task { await model.togglePinned(id: snip.id) }
                }
                if !snip.isPinned {
                    Button(SnipCommand.toggleDone.title(allSelectedAreDone: snip.isDone)) {
                        model.toggleDone(id: snip.id)
                    }
                    if model.canReorder(ids: contextSelection(for: snip.id)) {
                        Button("Move Up") {
                            let ids = contextSelection(for: snip.id)
                            Task { await model.moveSelectionNow(by: -1, ids: ids) }
                        }
                        Button("Move Down") {
                            let ids = contextSelection(for: snip.id)
                            Task { await model.moveSelectionNow(by: 1, ids: ids) }
                        }
                    }
                }
                Button(SnipCommand.delete.title) {
                    snipCommands.perform(.delete, on: [snip.id])
                }
            }
        }
    }

    private func previewSavedAttachments(
        _ attachments: [SnipAttachment],
        selected: SnipAttachment
    ) {
        Task { @MainActor in
            do {
                guard let preview = try await model.prepareAttachmentPreview(
                    attachments,
                    selected: selected
                ) else { return }
                onPreviewAttachments(preview.urls, preview.selectedURL)
            } catch is CancellationError {
                return
            } catch {
                model.presentError(error, operation: "attachment.prepare")
            }
        }
    }

    private func select(_ id: UUID) {
        model.selectSnip(id, modifiers: selectionModifiers(for: id))
        focusedTarget = .list(scope)
    }

    private func edit(_ id: UUID) {
        focusedTarget = nil
        model.runLibraryTask {
            let opened = await model.beginEditing(id)
            if !opened && model.editingID == nil && focusedTarget == nil {
                focusedTarget = model.restingFocusTarget
            }
        }
    }

    private func selectExclusively(_ id: UUID) {
        guard orderedSnipIDs.contains(id) else { return }
        model.applySelection(SnipSelection.Update(only: id))
        focusedTarget = .list(scope)
    }

    private func moveSelection(
        by offset: Int,
        extending: Bool,
        proxy: ScrollViewProxy
    ) {
        let update = SnipSelection.move(
            by: offset,
            orderedIDs: orderedSnipIDs,
            current: model.selectionState,
            extending: extending
        )
        guard update != model.selectionState else { return }
        model.applySelection(update)
        if let focus = update.focus {
            proxy.scrollTo(focus, anchor: .center)
        }
    }

    private func selectionModifiers(for id: UUID) -> SnipSelection.Modifiers {
        SnipSelection.Modifiers(cardInteractionController.clickModifiers(for: id))
    }

    private func selectAllVisible() {
        model.selectAllVisible()
        focusedTarget = .list(scope)
    }

    private func contextSelection(for id: UUID) -> Set<UUID> {
        model.selection.contains(id) ? model.selection : [id]
    }

    private func makeSelectionMenu(for ids: Set<UUID>) -> NSMenu {
        guard !ids.isEmpty else { return NSMenu() }
        let selectedSnips = model.snips.filter { ids.contains($0.id) }
        let movePurpose = ListDestinationPurpose.move(sourceListIDs: Set(selectedSnips.map(\.listID)))
        var menu = PanelRowMenu(kind: .snips, count: ids.count, pasteTitle: pasteTitle, use: panelUse.setting)
        menu.allPinned = selectedSnips.allSatisfy(\.isPinned)
        menu.canEdit = true
        menu.canMerge = SnipCommand.merge.isAvailable(for: ids.count)
        menu.canMarkDone = selectedSnips.contains { !$0.isDone && !$0.isPinned }
        menu.canMarkNotDone = selectedSnips.contains(where: \.isDone)
        menu.canDeliverInOrder = selectedSnips.allSatisfy(\.attachments.isEmpty)
        menu.moveTitle = movePurpose.title
        menu.mergeChord = chord(.merge)
        menu.doneChord = chord(.toggleDone)
        return menu.makeMenu { command in
            perform(command, on: ids)
        } submenu: { _, submenu in
            let destinations = movePurpose.destinations(in: model.lists)
            for list in destinations {
                submenu.addPanelAction(
                    list.displayName,
                    isEnabled: model.editingID == nil,
                    image: list.menuMarkImage(colorScheme: colorScheme)
                ) {
                    let orderedIDs = model.snips.filter { ids.contains($0.id) }.map(\.id)
                    Task { _ = await model.moveToList(ids: orderedIDs, listID: list.id) }
                }
            }
            if !destinations.isEmpty { submenu.addItem(.separator()) }
            submenu.addPanelAction(
                String(localized: "New List…"),
                isEnabled: model.editingID == nil,
                systemImage: "folder.badge.plus"
            ) {
                moveSelectionToNewList(ids)
            }
        }
    }

    private func perform(_ command: PanelRowCommand, on ids: Set<UUID>) {
        let snips = model.snips.filter { ids.contains($0.id) }
        switch command {
        case .copy: onDeliverSnips(.copy, snips)
        case .paste: onDeliverSnips(.paste, snips)
        case .togglePin:
            let pinned = !snips.allSatisfy(\.isPinned)
            Task { await model.setPinned(ids: ids, pinned: pinned) }
        case .edit:
            focusedTarget = nil
            snipCommands.perform(.edit, on: ids)
        case .merge: snipCommands.perform(.merge, on: ids)
        case .setDone(let done): model.setDone(done, ids: ids)
        case .inOrder: deliverInOrder(ids)
        case .delete: snipCommands.perform(.delete, on: ids)
        case .plainText, .preview, .moveToList, .addToList, .addTo: break
        }
    }

    /// Click order for a selection, list order for a range or a single row's menu.
    private func deliverInOrder(_ ids: Set<UUID>) {
        let ordered = ids.isSubset(of: model.selection)
            ? model.orderedSelectedSnips.filter { ids.contains($0.id) }
            : model.snips.filter { ids.contains($0.id) }
        guard ordered.count > 1, ordered.allSatisfy(\.attachments.isEmpty) else { return }
        onDeliverInOrder(ordered)
    }

}

struct PanelListKeyTarget: NSViewRepresentable {
    let slot: ReferenceWritableKeyPath<SnipSnapPanel, PanelListKeyTargetView?>
    let handleKeyDown: (NSEvent) -> Bool

    func makeNSView(context: Context) -> PanelListKeyTargetView {
        let view = PanelListKeyTargetView()
        view.slot = slot
        view.handleKeyDown = handleKeyDown
        return view
    }

    func updateNSView(_ view: PanelListKeyTargetView, context: Context) {
        view.handleKeyDown = handleKeyDown
    }
}

final class PanelListKeyTargetView: NSView {
    var slot: ReferenceWritableKeyPath<SnipSnapPanel, PanelListKeyTargetView?> = \.listKeyTarget
    var handleKeyDown: (NSEvent) -> Bool = { _ in false }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let panel = window as? SnipSnapPanel, panel[keyPath: slot] === self {
            panel[keyPath: slot] = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? SnipSnapPanel)?[keyPath: slot] = self
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private extension View {
    func panelListRowLayout() -> some View {
        padding(PanelListMetrics.rowInsets)
            .padding(.bottom, PanelListMetrics.rowSpacing)
    }
}

/// Starts a list's Done section and collapses or expands it.
private struct MacDoneSectionHeader: View {
    let section: SnipDoneSection
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: SnipSnapSpacing.relatedContent) {
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(section.isCollapsed ? 0 : 90))
                    .imageScale(.small)
                Text(section.headerTitle)
                Spacer(minLength: 0)
            }
            .appFont(.caption, weight: .semibold)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, PanelListMetrics.horizontalContentInset + SnipSnapSpacing.relatedContent)
        .padding(.top, PanelListMetrics.verticalContentInset)
        .padding(.bottom, PanelListMetrics.rowSpacing)
        .help(SnipDoneSection.toggleTitle(isCollapsed: section.isCollapsed))
        .accessibilityLabel(section.headerTitle)
        .accessibilityValue(section.isCollapsed ? String(localized: "Collapsed") : String(localized: "Expanded"))
        .accessibilityHint(SnipDoneSection.toggleTitle(isCollapsed: section.isCollapsed))
        .accessibilityIdentifier("done-section-header")
    }
}

/// Says how many Done snips the limits hide and shows them for now.
private struct MacDoneSectionFooter: View {
    let section: SnipDoneSection
    let tint: Color
    let reveal: () -> Void

    var body: some View {
        HStack(spacing: SnipSnapSpacing.relatedContent) {
            Text(section.hiddenTitle)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(SnipDoneSection.showHiddenTitle, action: reveal)
                .buttonStyle(.plain)
                .fontWeight(.semibold)
                .foregroundStyle(tint)
                .accessibilityIdentifier("done-section-show-hidden")
        }
        .appFont(.caption)
        .padding(.horizontal, PanelListMetrics.horizontalContentInset + SnipSnapSpacing.relatedContent)
        .padding(.vertical, PanelListMetrics.rowSpacing)
    }
}
