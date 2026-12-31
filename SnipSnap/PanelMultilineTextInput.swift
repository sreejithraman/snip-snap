import AppKit
import SnipSnapCore
import SwiftUI
import UniformTypeIdentifiers

enum PanelPastedImage: Equatable, Sendable {
    case data(fileName: String, data: Data)
    case file(URL)

    var fileName: String {
        switch self {
        case .data(let fileName, _): fileName
        case .file(let url): url.lastPathComponent
        }
    }
}

enum PanelImagePasteboard {
    static func images(from pasteboard: NSPasteboard = .general) -> [PanelPastedImage] {
        (pasteboard.pasteboardItems ?? []).compactMap(image(from:))
    }

    static func containsText(_ pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.availableType(from: [.string]) != nil
    }

    private static func image(from item: NSPasteboardItem) -> PanelPastedImage? {
        if let value = item.string(forType: .fileURL),
           let url = URL(string: value) {
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else {
                return nil
            }
            return .file(url)
        }

        let preferredTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]
        let imageType = preferredTypes.first(where: item.types.contains)
            ?? item.types.first {
                UTType($0.rawValue)?.conforms(to: .image) == true
            }
        if let imageType,
           let data = item.data(forType: imageType) {
            let suffix = UTType(imageType.rawValue)?.preferredFilenameExtension ?? "png"
            return .data(fileName: "Pasted Image.\(suffix)", data: data)
        }
        return nil
    }
}

enum PanelPastedImageStagingError: Error, LocalizedError, Sendable {
    case writeFailed

    var errorDescription: String? {
        String(localized: "Couldn’t prepare the pasted images. Try again.")
    }
}

enum PanelPastedImageStaging {
    nonisolated static func write(
        _ images: [PanelPastedImage],
        to directory: URL = FileManager.default.temporaryDirectory
    ) -> Result<[URL], PanelPastedImageStagingError> {
        var urls: [URL] = []
        do {
            for image in images {
                let pathExtension = URL(fileURLWithPath: image.fileName).pathExtension
                let suffix = pathExtension.isEmpty ? "png" : pathExtension
                let url = directory.appendingPathComponent(
                    "Snip Snap Paste \(UUID().uuidString).\(suffix)"
                )
                switch image {
                case .data(_, let data):
                    try data.write(to: url, options: .atomic)
                case .file(let sourceURL):
                    try FileManager.default.copyItem(at: sourceURL, to: url)
                }
                urls.append(url)
            }
            return .success(urls)
        } catch {
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
            return .failure(.writeFailed)
        }
    }
}

enum PanelTextInputReturnAction: Equatable {
    case submit
    case insertNewline
    case chooseDestination

    static func action(for modifiers: EventModifiers, offersDestinations: Bool = false) -> Self {
        if offersDestinations,
           modifiers.intersection([.command, .shift, .option, .control]) == .command {
            return .chooseDestination
        }
        return modifiers.contains(.shift) ? .insertNewline : .submit
    }
}

enum PanelTextInputLayout {
    static var lineHeight: CGFloat {
        let font = AppTypography.nativeFont(size: NSFont.preferredFont(forTextStyle: .body).pointSize)
        return ceil(font.ascender - font.descender + font.leading)
    }

    static func maximumHeight(
        lineRange: ClosedRange<Int>,
        lineSpacing: CGFloat
    ) -> CGFloat {
        let addedLineCount = max(lineRange.upperBound - 1, 0)
        return PanelControlMetrics.compactComposerHeight
            + CGFloat(addedLineCount) * (lineHeight + lineSpacing)
    }
}

enum PanelImagePasteCommand {
    static func matches(modifiers: NSEvent.ModifierFlags) -> Bool {
        let modifiers = modifiers.intersection(.deviceIndependentFlagsMask)
        let disallowedModifiers: NSEvent.ModifierFlags = [.shift, .control, .option]
        return modifiers.contains(.command)
            && modifiers.intersection(disallowedModifiers).isEmpty
    }
}

@MainActor
private final class PanelTextInputWindowReference {
    weak var window: NSWindow?
    var readPastedImages: () -> [PanelPastedImage] = { [] }
    var readPastedText: () -> String? = { nil }
    var pastedContentContainsText: () -> Bool = { false }
    var onPasteImages: ([PanelPastedImage]) -> Void = { _ in }
    var onPasteLargeText: (String) -> Void = { _ in }
}

private struct PanelTextInputWindowReader: NSViewRepresentable {
    let reference: PanelTextInputWindowReference
    let readPastedImages: () -> [PanelPastedImage]
    let readPastedText: () -> String?
    let pastedContentContainsText: () -> Bool
    let onPasteImages: ([PanelPastedImage]) -> Void
    let onPasteLargeText: (String) -> Void

    func makeNSView(context: Context) -> PanelTextInputWindowReaderView {
        updateReference()
        return PanelTextInputWindowReaderView(reference: reference)
    }

    func updateNSView(_ nsView: PanelTextInputWindowReaderView, context: Context) {
        nsView.reference = reference
        reference.window = nsView.window
        updateReference()
    }

    private func updateReference() {
        reference.readPastedImages = readPastedImages
        reference.readPastedText = readPastedText
        reference.pastedContentContainsText = pastedContentContainsText
        reference.onPasteImages = onPasteImages
        reference.onPasteLargeText = onPasteLargeText
    }
}

private final class PanelTextInputWindowReaderView: NSView {
    var reference: PanelTextInputWindowReference

    init(reference: PanelTextInputWindowReference) {
        self.reference = reference
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reference.window = window
    }
}

struct PanelMultilineTextInput: View {
    @Binding private var text: String
    private let prompt: String
    private let lineRange: ClosedRange<Int>
    private let lineSpacing: CGFloat
    private let isFocused: Bool
    private let isAcceptingKeyboardInput: Bool
    private let startsWithCaretAtEnd: Bool
    private let attachesDroppedFiles: Bool
    private let onFocusChange: (Bool) -> Void
    private let readPastedImages: () -> [PanelPastedImage]
    private let readPastedText: () -> String?
    private let pastedContentContainsText: () -> Bool
    private let onPasteImages: ([PanelPastedImage]) -> Void
    private let onPasteLargeText: (String) -> Void
    private let onChooseDestination: (() -> Void)?
    private let onSubmit: () -> Void

    @FocusState private var editorFocused: Bool
    @State private var restoresFocusAfterMenu = false
    @State private var placedStartingCaret = false
    @State private var keyEventMonitor: Any?
    @State private var windowReference = PanelTextInputWindowReference()

    init(
        _ prompt: String,
        text: Binding<String>,
        lineRange: ClosedRange<Int>,
        lineSpacing: CGFloat = 0,
        isFocused: Bool,
        isAcceptingKeyboardInput: Bool = true,
        startsWithCaretAtEnd: Bool = false,
        attachesDroppedFiles: Bool = false,
        onFocusChange: @escaping (Bool) -> Void,
        readPastedImages: @escaping () -> [PanelPastedImage] = {
            PanelImagePasteboard.images()
        },
        readPastedText: @escaping () -> String? = {
            NSPasteboard.general.string(forType: .string)
        },
        pastedContentContainsText: @escaping () -> Bool = {
            PanelImagePasteboard.containsText()
        },
        onPasteImages: @escaping ([PanelPastedImage]) -> Void = { _ in },
        onPasteLargeText: @escaping (String) -> Void = { _ in },
        onChooseDestination: (() -> Void)? = nil,
        onSubmit: @escaping () -> Void
    ) {
        self.prompt = prompt
        _text = text
        self.lineRange = lineRange
        self.lineSpacing = lineSpacing
        self.isFocused = isFocused
        self.isAcceptingKeyboardInput = isAcceptingKeyboardInput
        self.startsWithCaretAtEnd = startsWithCaretAtEnd
        self.attachesDroppedFiles = attachesDroppedFiles
        self.onFocusChange = onFocusChange
        self.readPastedImages = readPastedImages
        self.readPastedText = readPastedText
        self.pastedContentContainsText = pastedContentContainsText
        self.onPasteImages = onPasteImages
        self.onPasteLargeText = onPasteLargeText
        self.onChooseDestination = onChooseDestination
        self.onSubmit = onSubmit
    }

    var body: some View {
        TextField(prompt, text: $text, axis: .vertical)
        .textFieldStyle(.plain)
        .lineLimit(lineRange)
        .fixedSize(horizontal: false, vertical: true)
        .frame(
            maxHeight: PanelTextInputLayout.maximumHeight(
                lineRange: lineRange,
                lineSpacing: lineSpacing
            )
        )
        .appFont(.body)
        .foregroundStyle(SnipSnapColors.textPrimary)
        .lineSpacing(lineSpacing)
        .focused($editorFocused)
        .disabled(!isAcceptingKeyboardInput)
        .overlay {
            if attachesDroppedFiles {
                PanelTextInputFileDropCatcher(isFocused: editorFocused)
                    .accessibilityHidden(true)
            }
        }
        .onKeyPress(.return, phases: .down) { press in
            guard isAcceptingKeyboardInput else { return .ignored }
            switch PanelTextInputReturnAction.action(
                for: press.modifiers, offersDestinations: onChooseDestination != nil
            ) {
            case .submit:
                onSubmit()
                return .handled
            case .chooseDestination:
                onChooseDestination?()
                return .handled
            case .insertNewline:
                return .ignored
            }
        }
        .background {
            PanelTextInputWindowReader(
                reference: windowReference,
                readPastedImages: readPastedImages,
                readPastedText: readPastedText,
                pastedContentContainsText: pastedContentContainsText,
                onPasteImages: onPasteImages,
                onPasteLargeText: onPasteLargeText
            )
                .allowsHitTesting(false)
        }
        .onChange(of: isFocused, initial: true) { _, focused in
            editorFocused = focused && isAcceptingKeyboardInput
        }
        .onAppear {
            updateKeyEventMonitor(isEnabled: isFocused && isAcceptingKeyboardInput)
        }
        .onChange(of: isAcceptingKeyboardInput) { _, accepting in
            if accepting {
                editorFocused = restoresFocusAfterMenu || isFocused
                restoresFocusAfterMenu = false
            } else {
                restoresFocusAfterMenu = editorFocused
                editorFocused = false
            }
            updateKeyEventMonitor(isEnabled: editorFocused && accepting)
        }
        .onChange(of: editorFocused) { _, focused in
            updateKeyEventMonitor(isEnabled: focused && isAcceptingKeyboardInput)
            if focused, startsWithCaretAtEnd, !placedStartingCaret {
                placedStartingCaret = true
                // AppKit selects a field's text as it takes focus; move the caret after that.
                DispatchQueue.main.async { placeCaretAtEnd() }
            }
            onFocusChange(focused)
        }
        .onDisappear {
            updateKeyEventMonitor(isEnabled: false)
        }
    }

    private func placeCaretAtEnd() {
        guard let editor = windowReference.window?.firstResponder as? NSTextView, editor.isFieldEditor,
              !editor.hasMarkedText(), editor.string == text else { return }
        let end = NSRange(location: (editor.string as NSString).length, length: 0)
        editor.setSelectedRange(end)
        editor.scrollRangeToVisible(end)
    }

    private func updateKeyEventMonitor(isEnabled: Bool) {
        if isEnabled, keyEventMonitor == nil {
            keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.window === windowReference.window,
                      let fieldEditor = event.window?.firstResponder as? NSTextView else {
                    return event
                }
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if [36, 76].contains(event.keyCode),
                   modifiers.contains(.shift),
                   modifiers.intersection([.command, .control, .option]).isEmpty {
                    fieldEditor.insertNewlineIgnoringFieldEditor(nil)
                    return nil
                }
                guard PanelImagePasteCommand.matches(modifiers: event.modifierFlags),
                      event.charactersIgnoringModifiers?.lowercased() == "v" else {
                    return event
                }
                let images = windowReference.readPastedImages()
                if !images.isEmpty {
                    windowReference.onPasteImages(images)
                }
                if let pastedText = windowReference.readPastedText(),
                   LargePastedText.shouldAttach(pastedText) {
                    windowReference.onPasteLargeText(pastedText)
                    return nil
                }
                guard !images.isEmpty else { return event }
                return windowReference.pastedContentContainsText() ? event : nil
            }
        } else if !isEnabled, let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
            self.keyEventMonitor = nil
        }
    }
}
