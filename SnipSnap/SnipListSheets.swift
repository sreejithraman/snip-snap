import SwiftUI
import SnipSnapCore

private struct SnipListNameAndIconField: View {
    @Binding var name: String
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 8) {
            SnipListIconPicker(selection: $selection)
            TextField("List name", text: $name)
        }
    }
}

private struct SnipListIconPicker: View {
    @Binding var selection: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack(spacing: 5) {
                SnipListMarkView(
                    mark: ListIconSymbol.pickerMark(for: selection),
                    appearance: SnipListAppearance(preset: nil),
                    diameter: 20
                )

                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 34)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .accessibilityLabel("Choose list icon, current: \(SnipListIconOptions.title(for: selection))")
        .help("Choose List Icon")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SnipListIconBrowser(selection: $selection)
        }
    }
}

private struct SnipListIconBrowser: View {
    @Binding var selection: String
    var inlineAccent: SnipListAppearance?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchIsFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ListIconSearchField(query: $query)
                .focused($searchIsFocused)
                .submitScope()
                .padding(inlineAccent == nil ? 12 : 0)
                .padding(.bottom, inlineAccent == nil ? 0 : 8)

            if inlineAccent == nil { Divider() }

            ListIconGrid(selection: $selection, query: query, inlineAccent: inlineAccent) { dismiss() }
        }
        .frame(width: inlineAccent == nil ? 360 : nil, height: inlineAccent == nil ? 340 : nil)
        .onAppear {
            query = ""
            searchIsFocused = inlineAccent == nil
        }
    }
}

struct NewSnipListSheet: View {
    @ObservedObject var model: AppModel
    @Binding var isPresented: Bool
    let movingIDs: Set<UUID>
    @State private var name = ""
    @State private var systemImage = ""
    @State private var color: SnipListColorPreset?

    var body: some View {
        VStack(alignment: .leading) {
            Text("New list")
                .font(AppTypography.font(size: 15, weight: .semibold))
            SnipListNameAndIconField(name: $name, selection: $systemImage)
                .tint(SnipListAppearance(preset: color).color)
                .textFieldStyle(.automatic)
                .controlSize(.regular)
                .onSubmit(create)
            SnipListColorPicker(selection: $color)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                AppPrimaryActionButton { create() } label: {
                    Text("Create")
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
    }

    private func create() {
        let list = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !list.isEmpty else { return }
        Task {
            guard await model.createList(
                name: list,
                systemImage: systemImage,
                color: color,
                movingIDs: movingIDs
            ) else { return }
            name = ""
            isPresented = false
        }
    }
}

struct SnipListEditSheet: View {
    @ObservedObject var model: AppModel
    let list: SnipList
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var name: String
    @State private var systemImage: String
    @State private var color: SnipListColorPreset?
    @State private var showsIcons = false
    @State private var isSaving = false
    @FocusState private var nameIsFocused: Bool

    init(model: AppModel, list: SnipList, dismiss: @escaping () -> Void) {
        self.model = model
        self.list = list
        self.dismiss = dismiss
        _name = State(initialValue: list.name)
        _systemImage = State(initialValue: list.systemImage)
        _color = State(initialValue: list.color)
    }

    /// The list as it will look once saved.
    private var preview: SnipList {
        var preview = list
        if !cleanedName.isEmpty { preview.name = cleanedName }
        preview.systemImage = systemImage
        preview.color = color
        return preview
    }
    private var appearance: SnipListAppearance { preview.accent }
    private var cleanedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: SnipSnapSpacing.paneContentInset) {
            Text("Edit list")
                .appFont(.headline)

            HStack(spacing: SnipSnapSpacing.paneContentInset) {
                Button { showsIcons = true } label: {
                    SnipListMarkView(list: preview, diameter: 40)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: systemImage)
                        .frame(width: 64, height: 64)
                        .background(appearance.selectionFill, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "pencil.circle.fill")
                                .appFont(.body)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.primary, .background)
                                .offset(x: 4, y: 4)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose list icon, current: \(SnipListIconOptions.title(for: systemImage))")
                .help("Choose List Icon")
                .popover(isPresented: $showsIcons, arrowEdge: .bottom) {
                    SnipListIconBrowser(selection: $systemImage)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(cleanedName.isEmpty ? list.displayName : cleanedName)
                        .appFont(.title2, weight: .bold)
                        .lineLimit(2)
                        .foregroundStyle(appearance.color)
                    Text("Choose a look for your list.")
                        .appFont(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)

            VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent) {
                Text("Name").appFont(.subheadline, weight: .semibold)
                TextField("List name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($nameIsFocused)
                    .accessibilityLabel("List name")
                    .onSubmit(save)
            }

            SnipListColorPicker(selection: $color, automatic: SnipList.automaticColor(for: list.id))

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                AppPrimaryActionButton(action: save) {
                    Text(isSaving ? "Saving…" : "Save")
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(cleanedName.isEmpty)
            }
            .controlSize(.large)
        }
        .padding(SnipSnapSpacing.paneContentInset)
        .disabled(isSaving)
        .interactiveDismissDisabled(isSaving)
        .onAppear { nameIsFocused = true }
    }

    private func save() {
        guard !isSaving, !cleanedName.isEmpty else { return }
        isSaving = true
        Task {
            if await model.updateList(list, name: cleanedName, systemImage: systemImage, color: .set(color)) {
                dismiss()
            }
            isSaving = false
        }
    }
}

// MARK: Dev rail prototype

@MainActor @Observable
final class RailListSession {
    enum Action {
        case create(Set<UUID>)
        case edit(SnipList)
        case delete(SnipList)
    }

    let action: Action
    let id = UUID()
    let draft: InlineListDraft
    var isSaving: Bool { draft.isSaving }
    var failure: AppFailure?

    init(_ action: Action) {
        self.action = action
        if case .edit(let list) = action {
            draft = InlineListDraft(list: list, isNew: false, appearanceTab: .icon)
        } else {
            draft = InlineListDraft(list: nil, isNew: true, appearanceTab: .icon)
        }
    }

    var deleting: SnipList? {
        if case .delete(let list) = action { return list }
        return nil
    }

    var original: SnipList? {
        if case .edit(let list) = action { return list }
        return nil
    }

    var preview: SnipList? {
        guard deleting == nil else { return nil }
        return draft.preview(over: SnipList(
            id: original?.id ?? id, name: String(localized: "New List"), systemImage: "", position: 0
        ))
    }

    var accent: SnipListAppearance { draft.accent }
}

struct RailListEditor: View {
    let session: RailListSession
    @ObservedObject var model: AppModel
    let coordinator: AppCoordinator
    @FocusState private var nameFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var duplicate: SnipList? {
        guard !session.draft.cleanedName.isEmpty else { return nil }
        return SnipListNameAllocator.matching(session.draft.cleanedName, in: model.lists.filter {
            $0.id != session.original?.id
        })
    }

    private var canSave: Bool { !session.draft.cleanedName.isEmpty && duplicate == nil && !session.isSaving }

    var body: some View {
        @Bindable var draft = session.draft
        let shape = RoundedRectangle(cornerRadius: PanelShapeMetrics.paneCornerRadius, style: .continuous)
        VStack(spacing: SnipSnapSpacing.relatedContent) {
            VStack(alignment: .leading, spacing: SnipSnapSpacing.cardContentInset) {
                title
                ListAppearanceTabs(selection: $draft.appearanceTab)
                    .labelsHidden()
                    .controlSize(.large)

                Group {
                    switch session.draft.appearanceTab {
                    case .icon:
                        SnipListIconBrowser(selection: $draft.systemImage, inlineAccent: session.accent)
                    case .color:
                        ScrollView {
                            SnipListColorPicker(
                                selection: $draft.color,
                                automatic: session.draft.automaticColor,
                                showsTitle: false
                            )
                            .padding(.vertical, 8)
                        }
                    }
                }
                // Choices scroll out under the page's bottom edge.
                .padding(.bottom, -SnipSnapSpacing.paneContentInset)
            }
            .padding(SnipSnapSpacing.paneContentInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipShape(shape)
            .panelGlassSurface(in: shape)
            .panelSwitcherPressArea(in: shape)
            .overlay {
                PanelResizeSurface(minimumSize: PanelListSwitcherStyle.rail.minimumPanelSize)
                    .accessibilityHidden(true)
            }
            actions
        }
        .disabled(session.isSaving)
        .task {
            // The panel gives up its own focus as this opens, which would also clear this one.
            await Task.yield()
            nameFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(session.original == nil ? Text("New List") : Text("Edit List"))
    }

    private var title: some View {
        @Bindable var draft = session.draft
        return HStack(spacing: SnipSnapSpacing.cardContentInset) {
            if let preview = session.preview {
                Button { session.draft.appearanceTab = .icon } label: {
                    SnipListMarkView(mark: preview.displayMark, appearance: session.accent, diameter: 32)
                        .frame(width: 44, height: 44)
                        .background(session.accent.selectionFill, in: Circle())
                        .contentShape(Rectangle())
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.draft.systemImage)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose list icon, current: \(SnipListIconOptions.title(for: session.draft.systemImage))")
                .help("Choose List Icon")
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField("List name", text: $draft.name)
                    .textFieldStyle(.plain)
                    .font(AppTypography.font(size: 24, weight: .bold))
                    .foregroundStyle(session.accent.titleColor)
                    .tint(session.accent.controlTint)
                    .focused($nameFocused)
                    .onSubmit(save)
                    .onChange(of: session.draft.name) { _, _ in
                        if let failure = session.failure, failure.id == model.inlineFailure?.id {
                            model.dismissPresentedError()
                        }
                        session.failure = nil
                    }
                if let duplicate {
                    Text("You already have a “\(duplicate.name)” list.")
                        .appFont(.caption, weight: .medium)
                        .foregroundStyle(SnipSnapColors.textError)
                        .lineLimit(2)
                } else if let failure = session.failure {
                    Text(failure.message)
                        .appFont(.caption)
                        .foregroundStyle(SnipSnapColors.textError)
                        .lineLimit(3)
                }
            }
        }
    }

    private var actions: some View {
        ListEditorActions(
            draft: session.draft, isNew: session.original == nil, canSave: canSave,
            cancel: { coordinator.dismissRailList(session) }, save: save
        )
        .frame(height: PanelControlMetrics.compactComposerHeight)
    }

    private func save() {
        guard canSave, coordinator.panelDialogs.railList === session else { return }
        let draft = session.draft
        draft.operation = .saving
        Task {
            let saved: Bool
            switch session.action {
            case .create(let ids):
                saved = await model.createList(name: draft.cleanedName, systemImage: draft.systemImage,
                                               color: draft.color, movingIDs: ids)
            case .edit(let list):
                saved = await model.updateList(list, name: draft.cleanedName, systemImage: draft.systemImage,
                                               color: .set(draft.color))
            case .delete:
                return
            }
            draft.operation = .editing
            if saved {
                if !draft.systemImage.isEmpty { SnipListIconOptions.recordRecentIcon(draft.systemImage) }
                coordinator.dismissRailList(session)
            } else {
                session.failure = model.inlineFailure
                nameFocused = true
            }
        }
    }
}

struct RailDeleteAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGPoint>? { nil }
    static func reduce(value: inout Anchor<CGPoint>?, nextValue: () -> Anchor<CGPoint>?) {
        value = value ?? nextValue()
    }
}

struct RailDeletePrompt: View {
    let list: SnipList
    let anchor: Anchor<CGPoint>?
    let cancel: () -> Void
    let confirm: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @State private var height: CGFloat = 112
    @State private var visible = false

    var body: some View {
        GeometryReader { geometry in
            let center = anchor.map { geometry[$0].y } ?? geometry.size.height / 2
            let top = max(0, min(center - height / 2, geometry.size.height - height))
            let shape = RailCalloutShape(
                pointerY: anchor == nil ? nil : center - top, pointsRight: direction == .rightToLeft
            )
            VStack(alignment: .leading, spacing: 6) {
                Text("Delete \(list.name)?")
                    .appFont(.headline)
                    .lineLimit(3)
                Text("Its snips will move to Inbox.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer(minLength: 0)
                    Button("Cancel", action: cancel)
                        .keyboardShortcut(.cancelAction)
                    Button("Delete List", role: .destructive, action: confirm)
                        .buttonStyle(.borderedProminent)
                        .tint(Color(nsColor: .systemRed))
                }
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .padding(.top, 6)
            }
            .padding(SnipSnapSpacing.paneContentInset)
            .frame(width: 272, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            // Behind the content, so glass doesn't wash out the red button and the message.
            .background {
                Color.clear.glassEffect(.regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.75)), in: shape)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .scaleEffect(visible || reduceMotion ? 1 : 0.96, anchor: .leading)
            .opacity(visible ? 1 : 0)
            .padding(.leading, PanelRailMetrics.width + 16)
            .padding(.top, top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onAppear { withAnimation(.easeOut(duration: 0.14)) { visible = true } }
        }
    }
}

/// A rounded card with a pointer on the side nearest the rail.
private struct RailCalloutShape: Shape {
    let pointerY: CGFloat?
    let pointsRight: Bool

    func path(in rect: CGRect) -> Path {
        let radius = PanelShapeMetrics.paneCornerRadius
        let card = RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
        guard let pointerY else { return card }
        let y = rect.minY + min(max(pointerY, radius + 8), rect.height - radius - 8)
        let edge = pointsRight ? rect.maxX - 1 : rect.minX + 1
        var pointer = Path()
        pointer.move(to: CGPoint(x: edge, y: y - 8))
        pointer.addLine(to: CGPoint(x: edge + (pointsRight ? 9 : -9), y: y))
        pointer.addLine(to: CGPoint(x: edge, y: y + 8))
        pointer.closeSubpath()
        return card.union(pointer)
    }
}
