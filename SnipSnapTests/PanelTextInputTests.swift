import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    func testPanelFileDropValidationKeepsOnlyExistingFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapPanelDropTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("snip.md")
        try Data("# Snip".utf8).write(to: file)
        let missing = directory.appendingPathComponent("missing.md")

        XCTAssertEqual(
            PanelFileDropValidation.existingFiles(
                in: [directory, missing, URL(string: "https://example.com")!, file]
            ),
            [file]
        )
        XCTAssertEqual(
            PanelFileDropValidation.newFiles(in: [file, file], excluding: []),
            [file]
        )
        XCTAssertTrue(
            PanelFileDropValidation.newFiles(in: [file], excluding: [file]).isEmpty
        )
    }

    func testPanelImagePasteboardPrefersOnePNGPerItem() throws {
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("world.sree.snipsnap.image-paste.\(UUID().uuidString)")
        )
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        let png = Data([1, 2, 3])
        item.setData(Data([4, 5, 6]), forType: .tiff)
        item.setData(png, forType: .png)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        XCTAssertEqual(
            PanelImagePasteboard.images(from: pasteboard),
            [.data(fileName: "Pasted Image.png", data: png)]
        )
    }

    func testPanelImagePasteboardLeavesTextPasteToTheEditor() {
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("world.sree.snipsnap.text-paste.\(UUID().uuidString)")
        )
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("Keep as text", forType: .string))

        XCTAssertTrue(PanelImagePasteboard.images(from: pasteboard).isEmpty)
        XCTAssertTrue(PanelImagePasteboard.containsText(pasteboard))
    }

    func testImagePasteShortcutAllowsCapsLock() {
        XCTAssertTrue(
            PanelImagePasteCommand.matches(modifiers: [.command, .capsLock])
        )
    }

    func testImagePasteShortcutRejectsTextChangingModifiers() {
        XCTAssertFalse(
            PanelImagePasteCommand.matches(modifiers: [.command, .shift])
        )
        XCTAssertFalse(
            PanelImagePasteCommand.matches(modifiers: [.command, .option])
        )
        XCTAssertFalse(
            PanelImagePasteCommand.matches(modifiers: [.command, .control])
        )
    }

    func testPanelImagePasteboardReadsCopiedImageFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapPasteboardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Copied.png")
        let data = Data([10, 11, 12])
        try data.write(to: url)
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("world.sree.snipsnap.file-paste.\(UUID().uuidString)")
        )
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        XCTAssertEqual(PanelImagePasteboard.images(from: pasteboard), [.file(url)])
    }

    func testPanelImagePasteboardPrefersFileURLOverRenderedImageData() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapPasteboardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Original Name.png")
        try Data([1, 2, 3]).write(to: url)
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("world.sree.snipsnap.file-data-paste.\(UUID().uuidString)")
        )
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setData(Data([4, 5, 6]), forType: .png)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        XCTAssertEqual(PanelImagePasteboard.images(from: pasteboard), [.file(url)])
    }

    func testPanelImagePasteboardDoesNotAttachANonImageFileIcon() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapPasteboardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Notes.txt")
        try Data("notes".utf8).write(to: url)
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("world.sree.snipsnap.non-image-paste.\(UUID().uuidString)")
        )
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setData(Data([1, 2, 3]), forType: .tiff)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        XCTAssertTrue(PanelImagePasteboard.images(from: pasteboard).isEmpty)
    }

    @MainActor
    func testCommandVPastesImagesInPanelTextInput() throws {
        let image = PanelPastedImage.data(fileName: "Pasted Image.png", data: Data([1]))
        var pastedImages: [PanelPastedImage] = []
        let input = PanelMultilineTextInput(
            "Paste here",
            text: .constant(""),
            lineRange: 1...5,
            isFocused: true,
            onFocusChange: { _ in },
            readPastedImages: { [image] },
            pastedContentContainsText: { false },
            onPasteImages: { pastedImages = $0 },
            onSubmit: {}
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 80),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: input)
        window.makeKeyAndOrderFront(nil)
        let textField = try XCTUnwrap(waitForTextField(in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(textField))
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 9
            )
        )

        NSApp.sendEvent(event)

        XCTAssertEqual(pastedImages, [image])
    }

    @MainActor
    func testCommandVAttachesLargeTextAndLeavesTheFieldUnchanged() throws {
        let pasted = String(repeating: "p", count: LargePastedText.attachmentCharacterLimit)
        let value = PanelTextValue("keep")
        var attached: [String] = []
        let input = PanelMultilineTextInput(
            "Paste here",
            text: Binding(
                get: { value.text },
                set: { value.text = $0 }
            ),
            lineRange: 1...5,
            isFocused: true,
            onFocusChange: { _ in },
            readPastedImages: { [] },
            readPastedText: { pasted },
            pastedContentContainsText: { true },
            onPasteLargeText: { attached.append($0) },
            onSubmit: {}
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 80),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: input)
        window.makeKeyAndOrderFront(nil)
        let textField = try XCTUnwrap(waitForTextField(in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(textField))
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 9
            )
        )

        NSApp.sendEvent(event)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))

        XCTAssertEqual(attached, [pasted])
        XCTAssertEqual(value.text, "keep")
    }

    @MainActor
    func testCommandVDoesNotAttachShortText() throws {
        var attached: [String] = []
        var didReadText = false
        let input = PanelMultilineTextInput(
            "Paste here",
            text: .constant(""),
            lineRange: 1...5,
            isFocused: true,
            onFocusChange: { _ in },
            readPastedImages: { [] },
            readPastedText: {
                didReadText = true
                return "short"
            },
            pastedContentContainsText: { true },
            onPasteLargeText: { attached.append($0) },
            onSubmit: {}
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 80),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: input)
        window.makeKeyAndOrderFront(nil)
        let textField = try XCTUnwrap(waitForTextField(in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(textField))
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 9
            )
        )

        NSApp.sendEvent(event)

        XCTAssertTrue(didReadText, "Cmd-V reached the paste handler")
        XCTAssertTrue(attached.isEmpty)
    }

    @MainActor
    func testCommandVAttachesLargeTextAlongWithImages() throws {
        let pasted = String(repeating: "p", count: LargePastedText.attachmentCharacterLimit)
        let image = PanelPastedImage.data(fileName: "Pasted Image.png", data: Data([1]))
        var pastedImages: [PanelPastedImage] = []
        var attachedText: [String] = []
        let input = PanelMultilineTextInput(
            "Paste here",
            text: .constant("keep"),
            lineRange: 1...5,
            isFocused: true,
            onFocusChange: { _ in },
            readPastedImages: { [image] },
            readPastedText: { pasted },
            pastedContentContainsText: { true },
            onPasteImages: { pastedImages = $0 },
            onPasteLargeText: { attachedText.append($0) },
            onSubmit: {}
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 80),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: input)
        window.makeKeyAndOrderFront(nil)
        let textField = try XCTUnwrap(waitForTextField(in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(textField))
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "v",
                charactersIgnoringModifiers: "v",
                isARepeat: false,
                keyCode: 9
            )
        )

        NSApp.sendEvent(event)

        XCTAssertEqual(pastedImages, [image])
        XCTAssertEqual(attachedText, [pasted])
    }

    @MainActor
    func testShiftReturnInsertsNewlineInPanelTextInputAtTheSelection() throws {
        let value = PanelTextValue("firstsecond")
        var submitted = false
        let input = PanelMultilineTextInput(
            "Add to Inbox…",
            text: Binding(
                get: { value.text },
                set: { value.text = $0 }
            ),
            lineRange: 1...5,
            isFocused: true,
            onFocusChange: { _ in },
            onSubmit: { submitted = true }
        )
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 80),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: input)
        window.makeKeyAndOrderFront(nil)
        let textField = try XCTUnwrap(waitForTextField(in: window.contentView))
        textField.selectText(nil)
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        fieldEditor.setSelectedRange(NSRange(location: 5, length: 0))
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .shift,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            )
        )

        NSApp.sendEvent(event)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))

        XCTAssertEqual(value.text, "first\nsecond")
        XCTAssertFalse(submitted)
    }

    func testPlainReturnSubmitsTextInput() {
        XCTAssertEqual(PanelTextInputReturnAction.action(for: []), .submit)
    }

    func testShiftReturnInsertsNewlineInTextInput() {
        XCTAssertEqual(PanelTextInputReturnAction.action(for: [.shift]), .insertNewline)
    }

    func testCommandReturnChoosesADestinationOnlyForTheComposer() {
        XCTAssertEqual(
            PanelTextInputReturnAction.action(for: [.command], offersDestinations: true),
            .chooseDestination
        )
        XCTAssertEqual(PanelTextInputReturnAction.action(for: [.command]), .submit)
    }
}

@MainActor
private final class PanelTextValue {
    var text: String

    init(_ text: String) {
        self.text = text
    }
}
