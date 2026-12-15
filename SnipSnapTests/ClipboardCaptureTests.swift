import AppKit
import SnipSnapCore
import SnipSnapPersistence
import XCTest
@testable import SnipSnap

extension ClipboardHistoryTests {
    func testCapturesAndRestoresEveryPasteboardItem() throws {
        let context = try makeContext()
        let firstURL = URL(fileURLWithPath: "/tmp/first.md")
        let secondURL = URL(fileURLWithPath: "/tmp/second.md")
        writeFileURLs([firstURL, secondURL], to: context.pasteboard)

        context.history.poll()

        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertEqual(entry.items.count, 2)
        XCTAssertEqual(entry.fileURLs, [firstURL, secondURL])

        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.setString("replacement", forType: .string))
        XCTAssertTrue(context.history.restore(entry))
        XCTAssertEqual(context.pasteboard.pasteboardItems?.count, 2)
        XCTAssertEqual(
            context.pasteboard.pasteboardItems?.compactMap { $0.string(forType: .fileURL) },
            [firstURL.absoluteString, secondURL.absoluteString]
        )
    }

    func testCaptureRestoresSourceSpecificPasteboardForms() throws {
        let context = try makeContext()
        let customType = NSPasteboard.PasteboardType.rtf
        let item = NSPasteboardItem()
        item.setString("Visible text", forType: .string)
        item.setData(Data([0x01, 0x02, 0x03]), forType: customType)
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([item]))

        context.history.poll()
        let entry = try XCTUnwrap(context.history.entries.first)
        context.pasteboard.clearContents()

        XCTAssertTrue(context.history.restore(entry))
        XCTAssertEqual(
            context.pasteboard.data(forType: customType),
            Data([0x01, 0x02, 0x03])
        )
    }

    func testRestoreDoesNotReplaceStoredRTFWhenFilesArePresent() throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("formatted-history.txt")
        try Data("Attachment".utf8).write(to: source)
        let font = NSFont.boldSystemFont(ofSize: 18)
        let attributed = NSAttributedString(
            string: "Bold text",
            attributes: [.font: font]
        )
        let rtf = try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        let primary = NSPasteboardItem()
        primary.setString("Bold text", forType: .string)
        primary.setData(rtf, forType: .rtf)
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([primary, source as NSURL]))

        context.history.poll()
        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertTrue(context.history.restore(entry))
        XCTAssertEqual(context.pasteboard.data(forType: .rtf), rtf)
        XCTAssertNotNil(context.pasteboard.data(forType: .rtfd))

        let target = pastedRichText(from: context.pasteboard)
        let restoredFont = try XCTUnwrap(target.textStorage?.attribute(
            .font,
            at: 0,
            effectiveRange: nil
        ) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: restoredFont).contains(.boldFontMask))
    }

    func testCaptureRestoresMixedSnipRichText() async throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("mixed-history.txt")
        try Data("Attachment".utf8).write(to: source)
        let writers = SnipPasteboardExport(
            text: "Keep this text",
            attachmentURLs: [source]
        ).pasteboardWriters()
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects(writers))

        context.history.poll()
        await context.history.waitForPendingCapture()
        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertEqual(entry.plainText, "Keep this text")
        XCTAssertTrue(context.history.restore(entry))

        let target = pastedRichText(from: context.pasteboard)
        XCTAssertTrue(target.string.contains("Keep this text"))
        XCTAssertEqual(attachmentCount(in: target), 1)
    }

    func testRestoreRebuildsMixedRichTextDroppedByTheHistoryLimit() async throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("large-mixed-history.bin")
        try Data(
            repeating: 7,
            count: ClipboardHistoryState.representationByteLimit + 1
        ).write(to: source)
        let writers = SnipPasteboardExport(
            text: "Keep this large text",
            attachmentURLs: [source]
        ).pasteboardWriters()
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects(writers))

        context.history.poll()
        await context.history.waitForPendingCapture()
        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertFalse(entry.items.flatMap(\.representations).contains {
            $0.type == NSPasteboard.PasteboardType.rtfd.rawValue
        })
        XCTAssertTrue(context.history.restore(entry))

        let target = pastedRichText(from: context.pasteboard)
        XCTAssertTrue(target.string.contains("Keep this large text"))
        XCTAssertEqual(attachmentCount(in: target), 1)
    }

    func testRestoreRebuildsMixedRichTextFromTheReadableFiles() throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let readable = directory.appendingPathComponent("readable-history.txt")
        let missing = directory.appendingPathComponent("missing-history.txt")
        try Data("Attachment".utf8).write(to: readable)
        let primary = NSPasteboardItem()
        primary.setString("Keep partial text", forType: .string)
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([
            primary,
            readable as NSURL,
            missing as NSURL
        ]))

        context.history.poll()
        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertEqual(entry.fileURLs, [readable, missing])
        XCTAssertTrue(context.history.restore(entry))

        let target = pastedRichText(from: context.pasteboard)
        XCTAssertTrue(target.string.contains("Keep partial text"))
        XCTAssertEqual(attachmentCount(in: target), 1)
    }

    func testRestoreDoesNotRepeatOtherTextItemsInRebuiltRichText() throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("multi-text-history.txt")
        try Data("Attachment".utf8).write(to: source)
        let first = NSPasteboardItem()
        first.setString("First", forType: .string)
        let second = NSPasteboardItem()
        second.setString("Second", forType: .string)
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([first, second, source as NSURL]))

        context.history.poll()
        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertTrue(context.history.restore(entry))

        let restored = try XCTUnwrap(context.pasteboard.pasteboardItems)
        XCTAssertEqual(restored.compactMap { $0.string(forType: .string) }, ["First", "Second"])
        let data = try XCTUnwrap(restored[0].data(forType: .rtfd))
        let richText = try NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.rtfd],
            documentAttributes: nil
        )
        XCTAssertFalse(richText.string.contains("Second"))
    }

    func testRestoreRebuildsRTFDFromStoredRTFOrHTMLText() throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("formatted-only-history.txt")
        try Data("Attachment".utf8).write(to: source)
        let attributed = NSAttributedString(string: "Formatted only")

        for (pasteboardType, documentType) in [
            (NSPasteboard.PasteboardType.rtf, NSAttributedString.DocumentType.rtf),
            (.html, .html)
        ] {
            let data = try attributed.data(
                from: NSRange(location: 0, length: attributed.length),
                documentAttributes: [.documentType: documentType]
            )
            let item = NSPasteboardItem()
            item.setData(data, forType: pasteboardType)
            context.pasteboard.clearContents()
            XCTAssertTrue(context.pasteboard.writeObjects([item, source as NSURL]))

            context.history.poll()
            let entry = try XCTUnwrap(context.history.entries.first)
            XCTAssertTrue(context.history.restore(entry))
            XCTAssertEqual(context.pasteboard.data(forType: pasteboardType), data)
            let rtfd = try XCTUnwrap(context.pasteboard.data(forType: .rtfd))
            let rebuilt = try NSAttributedString(
                data: rtfd,
                options: [.documentType: NSAttributedString.DocumentType.rtfd],
                documentAttributes: nil
            )
            XCTAssertTrue(rebuilt.string.contains("Formatted only"))
        }
    }

    func testCaptureExtractsTextFromAnRTFDOnlyItem() async throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("rtfd-only.txt")
        try Data("Attachment".utf8).write(to: source)
        let exportItem = try XCTUnwrap(
            SnipPasteboardExport(
                text: "Searchable text",
                attachmentURLs: [source]
            ).pasteboardWriters().first as? NSPasteboardItem
        )
        let richData = try XCTUnwrap(exportItem.data(forType: .rtfd))
        let richItem = NSPasteboardItem()
        richItem.setData(richData, forType: .rtfd)
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([richItem]))

        context.history.poll()
        await context.history.waitForPendingCapture()

        XCTAssertEqual(context.history.entries.first?.plainText, "Searchable text\n")
        XCTAssertTrue(context.history.entries.first?.searchText.contains("Searchable text") == true)
    }

    func testRTFDTextExtractionKeepsLineBreakBeforeAnInterleavedAttachment() async throws {
        let context = try makeContext()
        let richText = NSMutableAttributedString(string: "before\n")
        let attachment = NSTextAttachment(data: Data([1]), ofType: "public.data")
        richText.append(NSAttributedString(attachment: attachment))
        richText.append(NSAttributedString(string: "after"))
        let data = try richText.data(
            from: NSRange(location: 0, length: richText.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
        let item = NSPasteboardItem()
        item.setData(data, forType: .rtfd)
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([item]))

        context.history.poll()
        await context.history.waitForPendingCapture()

        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertEqual(entry.plainText, "before\nafter")
        XCTAssertFalse(entry.canEditClipboardText)
        XCTAssertNil(ClipboardSeparator.lines.merge([entry, clipboardEntry("other")]))
    }

    func testCaptureSkipsUnsupportedAndOversizedRepresentations() throws {
        let context = try makeContext()
        let item = NSPasteboardItem()
        item.setString("Visible text", forType: .string)
        item.setData(
            Data(repeating: 7, count: ClipboardHistoryState.representationByteLimit + 1),
            forType: .png
        )
        item.setData(Data([1, 2, 3]), forType: .init("world.sree.snipsnap.tests.unsupported"))
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([item]))

        context.history.poll()

        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertEqual(entry.items.flatMap(\.representations).map(\.type), [NSPasteboard.PasteboardType.string.rawValue])
    }

    func testLargeCaptureFinishesThroughTheBackgroundProcessingPath() async throws {
        let context = try makeContext()
        let item = NSPasteboardItem()
        item.setString("Large image", forType: .string)
        item.setData(
            Data(repeating: 7, count: ClipboardHistory.backgroundProcessingThreshold),
            forType: .png
        )
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([item]))

        context.history.poll()
        await context.history.waitForPendingCapture()

        let entry = try XCTUnwrap(context.history.entries.first)
        XCTAssertEqual(entry.text, "Large image")
        XCTAssertEqual(entry.imageRepresentations.first?.data.count, ClipboardHistory.backgroundProcessingThreshold)
    }

    func testCaptureNowRecordsTheCurrentPasteboard() throws {
        let context = try makeContext()
        writeText("Initial", to: context.pasteboard)
        context.history.poll()
        writeText("App copy", to: context.pasteboard)
        context.history.captureNow(from: context.pasteboard)

        XCTAssertEqual(context.history.entries.map(\.text), ["App copy", "Initial"])
    }

    func testRestoreMovesTheEntryToTheTop() throws {
        let context = try makeContext()
        writeText("Older", to: context.pasteboard)
        context.history.poll()
        writeText("Newer", to: context.pasteboard)
        context.history.poll()
        let older = try XCTUnwrap(context.history.entries.last)

        XCTAssertTrue(context.history.restore(older))
        XCTAssertEqual(context.history.entries.map(\.text), ["Older", "Newer"])
        XCTAssertEqual(context.history.entries.first?.id, older.id)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "Older")
    }

    /// Pastes `pasteboard` into a rich text view that accepts attachments.
    private func pastedRichText(
        from pasteboard: NSPasteboard, file: StaticString = #filePath, line: UInt = #line
    ) -> NSTextView {
        let target = NSTextView()
        target.isRichText = true
        target.importsGraphics = true
        XCTAssertTrue(target.readSelection(from: pasteboard), file: file, line: line)
        return target
    }

    private func attachmentCount(in textView: NSTextView) -> Int {
        var attachmentCount = 0
        textView.textStorage?.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: textView.textStorage?.length ?? 0)
        ) { value, _, _ in
            if value != nil {
                attachmentCount += 1
            }
        }
        return attachmentCount
    }

    func testPauseAndScopedSuppressionSkipChanges() throws {
        let context = try makeContext()
        writeText("Initial", to: context.pasteboard)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["Initial"])

        context.history.setPaused(true)
        writeText("While paused", to: context.pasteboard)
        context.history.poll()
        context.history.setPaused(false)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["Initial"])

        let token = context.history.beginSuppression()
        writeText("Temporary copy", to: context.pasteboard)
        context.history.poll()
        context.history.endSuppression(token)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["Initial"])

        writeText("User copy", to: context.pasteboard)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["User copy", "Initial"])
    }

    func testPausingDuringGeneralBoardConversionAdmitsNothing() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(capture: (generalPasteboard: true, conversion: gate.convert))
        writeText("Copied before pause", to: context.pasteboard)

        context.history.poll()
        try await waitUntil { gate.isHolding }
        context.history.setPaused(true)
        gate.release()
        await context.history.flushPersistence()

        context.history.setPaused(false)
        writeText("Copied after resume", to: context.pasteboard)
        context.history.poll()
        await context.history.waitForPendingCapture()
        XCTAssertEqual(context.history.entries.map(\.text), ["Copied after resume"])
    }

    func testSuppressingDuringGeneralBoardConversionAdmitsNothing() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(capture: (generalPasteboard: true, conversion: gate.convert))
        writeText("Copied before suppression", to: context.pasteboard)

        context.history.poll()
        try await waitUntil { gate.isHolding }
        let token = context.history.beginSuppression()
        gate.release()
        await context.history.flushPersistence()

        context.history.endSuppression(token)
        writeText("Copied after suppression", to: context.pasteboard)
        context.history.poll()
        await context.history.waitForPendingCapture()
        XCTAssertEqual(context.history.entries.map(\.text), ["Copied after suppression"])
    }

    func testPausingOrSuppressingBeforeTheGeneralBoardReadAdmitsNothing() async throws {
        let context = try makeContext(capture: (generalPasteboard: true, conversion: { build in build() }))
        writeText("Copied before pause", to: context.pasteboard)
        context.history.poll()
        context.history.setPaused(true)
        await context.history.flushPersistence()
        context.history.setPaused(false)

        writeText("Copied before suppression", to: context.pasteboard)
        context.history.poll()
        let token = context.history.beginSuppression()
        await context.history.flushPersistence()
        context.history.endSuppression(token)

        XCTAssertTrue(context.history.entries.isEmpty)
    }

    func testClearingBeforeTheGeneralBoardReadKeepsTheCopyForTheNextPoll() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(
            persistedEntries: [clipboardEntry("Earlier")],
            capture: (generalPasteboard: true, conversion: gate.convert)
        )
        await context.history.flushPersistence()
        writeText("Copied during clear", to: context.pasteboard)

        context.history.poll()
        context.history.clear()
        context.history.poll()
        try await waitUntil { gate.isHolding && context.history.entries.isEmpty }
        gate.release()
        await context.history.flushPersistence()

        XCTAssertEqual(context.history.entries.map(\.text), ["Copied during clear"])
    }

    func testPausingDuringLargeCaptureConversionAdmitsNothing() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(capture: (generalPasteboard: false, conversion: gate.convert))
        let item = NSPasteboardItem()
        item.setString("Large private image", forType: .string)
        item.setData(
            Data(repeating: 7, count: ClipboardHistory.backgroundProcessingThreshold),
            forType: .png
        )
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([item]))

        context.history.poll()
        try await waitUntil { gate.isHolding }
        context.history.setPaused(true)
        gate.release()
        await context.history.flushPersistence()

        XCTAssertTrue(context.history.entries.isEmpty)
    }

    func testSkipOnceIgnoresExactlyOneChangeAndCancelDoesNotLeakAnUnpolledCopy() async throws {
        let context = try makeContext()
        await context.history.waitForInitialLoad()
        context.history.setSkipsNextCopy(true)
        context.history.poll()
        XCTAssertTrue(context.history.skipsNextCopy)
        writeText("Private", to: context.pasteboard)
        context.history.poll()
        context.history.poll()
        XCTAssertFalse(context.history.skipsNextCopy)
        context.history.setSkipsNextCopy(true)
        writeText("Private too", to: context.pasteboard)
        context.history.setSkipsNextCopy(false)
        context.history.poll()
        writeText("Allowed", to: context.pasteboard)
        context.history.poll()
        await context.history.flushPersistence()
        let persisted = try await context.history.sharedStore.load()
        XCTAssertEqual(persisted.entries.map(\.text), ["Allowed"])
        XCTAssertEqual(context.history.entries.map(\.text), ["Allowed"])
        context.history.setSkipsNextCopy(true)
        context.history.setPaused(true)
        XCTAssertFalse(context.history.skipsNextCopy)
    }

    func testRestoreRejectsANewerCopyWhilePreparingTheNextEntry() async throws {
        let context = try makeContext()
        let history = context.history
        await history.waitForInitialLoad()
        XCTAssertTrue(history.restore(clipboardEntry("first")))
        let receipt = history.pasteboardChangeCount
        let prepared = history.resolvedEntry(clipboardEntry("next"))
        writeText("newer", to: context.pasteboard)
        let afterCopy = history.pasteboardChangeCount
        XCTAssertNil(prepared.write(to: context.pasteboard, asPlainText: false, ifChangeCountIs: receipt))
        XCTAssertNil(history.restoreWithChangeCount(prepared, asPlainText: false, ifChangeCountIs: receipt))
        XCTAssertEqual(history.pasteboardChangeCount, afterCopy)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "newer")
        XCTAssertFalse(history.entries.contains { $0.id == prepared.id })
        await history.flushPersistence()
    }

    func testSkipSurvivesRestoresAndSuppressedChangesAcrossExclusionUpdates() async throws {
        let context = try makeContext()
        let history = context.history
        history.setExcludedApplication("test.private", name: "Private")
        history.setSkipsNextCopy(true)
        XCTAssertTrue(history.restore(clipboardEntry("Restored")))
        history.applicationDidDeactivate("test.private")
        XCTAssertTrue(history.skipsNextCopy)
        let hold = history.beginSuppression()
        writeText("Suppressed", to: context.pasteboard)
        history.endSuppression(hold)
        history.setExcludedApplication("test.private", name: nil)
        XCTAssertTrue(history.skipsNextCopy)
        writeText("Skip this", to: context.pasteboard)
        history.poll()
        XCTAssertFalse(history.skipsNextCopy)
        writeText("Allowed", to: context.pasteboard)
        history.poll()
        await history.flushPersistence()
        XCTAssertEqual(history.entries.map(\.text), ["Allowed", "Restored"])
    }

    func testExclusionsCoverFrontmostSourceMarkerAndFastSwitchBeforePoll() async throws {
        let excluded = "test.private"
        let context = try makeContext(frontmostApplication: { ("test.public", "Public") })
        context.history.setExcludedApplication(excluded, name: "Private")
        writeText("Switched", to: context.pasteboard)
        context.history.applicationDidDeactivate(excluded)
        context.history.poll()
        let item = NSPasteboardItem()
        item.setString("Marked", forType: .string)
        item.setString(excluded, forType: .init("org.nspasteboard.source"))
        context.pasteboard.clearContents()
        XCTAssertTrue(context.pasteboard.writeObjects([item]))
        context.history.poll()
        writeText("Allowed", to: context.pasteboard)
        context.history.poll()
        await context.history.flushPersistence()
        XCTAssertEqual(context.history.entries.map(\.text), ["Allowed"])
        XCTAssertEqual(context.history.entries.first?.sourceApplication, "Public")
        let reloaded = ClipboardHistory(
            pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL,
            frontmostApplication: { (excluded, "Private") }
        )
        await reloaded.waitForInitialLoad()
        XCTAssertEqual(reloaded.excludedApplications, [excluded: "Private"])
        writeText("Ignored at source", to: context.pasteboard)
        reloaded.poll()
        reloaded.setExcludedApplication(excluded, name: nil)
        reloaded.poll()
        XCTAssertEqual(reloaded.entries.map(\.text), ["Allowed"])
        writeText("Newly allowed", to: context.pasteboard)
        reloaded.poll()
        XCTAssertEqual(reloaded.entries.map(\.text), ["Newly allowed", "Allowed"])
        await reloaded.flushPersistence()
    }

    func testNewExclusionInvalidatesInFlightCaptureBeforePersistence() async throws {
        let gate = ClipboardConversionGate()
        let context = try makeContext(
            frontmostApplication: { ("test.private", "Private") },
            capture: (generalPasteboard: true, conversion: gate.convert)
        )
        writeText("In flight", to: context.pasteboard)
        context.history.poll()
        try await waitUntil { gate.isHolding }
        context.history.setExcludedApplication("test.private", name: "Private")
        gate.release()
        await context.history.flushPersistence()
        context.history.poll()
        await context.history.waitForPendingCapture()
        XCTAssertTrue(context.history.entries.isEmpty)
        XCTAssertTrue(context.history.pendingUploadIDs.isEmpty)
        let saved = try await context.history.sharedStore.load()
        XCTAssertTrue(saved.entries.isEmpty)
    }

    func testPrivateCaptureDoesNotRequestPromisedData() async throws {
        let context = try makeContext(frontmostApplication: { ("test.active", "Active") })
        let history = context.history
        func check(_ rule: String, marker: String? = nil) async {
            let provider = ClipboardPrivateDataProvider()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string])
            if let marker { item.setString(marker, forType: .init("org.nspasteboard.source")) }
            context.pasteboard.clearContents()
            XCTAssertTrue(context.pasteboard.writeObjects([item]))
            history.poll()
            await history.flushPersistence()
            XCTAssertFalse(provider.didRead, rule)
            XCTAssertTrue(history.entries.isEmpty, rule)
        }
        history.setPaused(true)
        await check("Paused")
        history.setPaused(false)
        history.setSkipsNextCopy(true)
        await check("Skip next copy")
        history.setExcludedApplication("test.private", name: "Private")
        await check("Source marker", marker: "test.private")
        history.setExcludedApplication("test.active", name: "Active")
        await check("Frontmost application")
    }

    func testAlternateImageRepresentationsAreAvailableToRestoreAndPreview() async throws {
        let context = try makeContext()
        for type in ["public.jpeg", "public.heic"] {
            let data = Data(type.utf8)
            let item = NSPasteboardItem()
            item.setData(data, forType: .init(type))
            context.pasteboard.clearContents()
            XCTAssertTrue(context.pasteboard.writeObjects([item]))
            context.history.poll()
            let entry = try XCTUnwrap(context.history.entries.first)
            XCTAssertEqual(entry.standaloneImageRepresentations.first?.data, data)
            XCTAssertTrue(context.history.restore(entry))
            XCTAssertEqual(context.pasteboard.data(forType: .init(type)), data)
        }
        await context.history.flushPersistence()
    }

    func testShorterHistoryLimitPersistsAndUnpinningReappliesIt() async throws {
        var entries = (0..<12).map { index -> ClipboardEntry in
            var entry = clipboardEntry("\(index)")
            entry.capturedAt = Date(timeIntervalSince1970: Double(index))
            return entry
        }
        entries[0].pinnedAt = Date()
        let context = try makeContext(persistedEntries: entries)
        await context.history.waitForInitialLoad()
        XCTAssertFalse(context.history.wouldRemoveOnUnpin(entries[0].id))
        context.history.setHistoryLimit(10)
        await context.history.flushPersistence()
        XCTAssertTrue(context.history.wouldRemoveOnUnpin(entries[0].id))
        XCTAssertFalse(context.history.wouldRemoveOnUnpin(entries[11].id))
        XCTAssertEqual(context.history.entries.count, 11)
        XCTAssertEqual(context.history.entries.first?.id, entries[0].id)
        XCTAssertFalse(context.history.entries.contains { $0.id == entries[1].id })
        await context.history.togglePinned(id: entries[0].id)
        await context.history.flushPersistence()
        XCTAssertFalse(context.history.pendingUploadIDs.contains(entries[0].id))
        let store = ClipboardHistoryStore(url: context.storeURL)
        _ = try await store.merge(ClipboardHistoryState(entries: [entries[0]]))
        let reloaded = ClipboardHistory(
            pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL
        )
        await reloaded.waitForInitialLoad()
        XCTAssertEqual(reloaded.historyLimit, 10)
        XCTAssertEqual(reloaded.entries.map(\.text), (2...11).reversed().map(String.init))
        reloaded.setHistoryLimit(0)
        XCTAssertEqual(reloaded.historyLimit, 10)
        reloaded.setHistoryLimit(100)
        XCTAssertEqual(reloaded.entries.count, 10)
    }

    func testPauseSurvivesRelaunch() throws {
        let context = try makeContext()
        context.history.setPaused(true)

        let reopened = ClipboardHistory(
            pasteboard: context.pasteboard,
            defaults: context.defaults,
            storeURL: context.storeURL
        )

        XCTAssertTrue(reopened.isPaused)
        writeText("Ignored after relaunch", to: context.pasteboard)
        reopened.poll()
        XCTAssertTrue(reopened.entries.isEmpty)
    }
}

private final class ClipboardConversionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var holdsNextConversion = true
    private var heldConversion: CheckedContinuation<Void, Never>?

    var isHolding: Bool {
        lock.withLock { heldConversion != nil }
    }

    func convert(_ build: @escaping @Sendable () -> ClipboardEntry) async -> ClipboardEntry {
        await withCheckedContinuation { continuation in
            let holds = lock.withLock {
                guard holdsNextConversion else { return false }
                holdsNextConversion = false
                heldConversion = continuation
                return true
            }
            if !holds { continuation.resume() }
        }
        return build()
    }

    func release() {
        let continuation = lock.withLock {
            defer { heldConversion = nil }
            return heldConversion
        }
        continuation?.resume()
    }
}

private final class ClipboardPrivateDataProvider: NSObject, NSPasteboardItemDataProvider {
    private(set) var didRead = false
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        didRead = true
        item.setString("Private", forType: type)
    }
}
