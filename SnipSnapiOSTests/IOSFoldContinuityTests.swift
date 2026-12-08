import QuickLook
import SnipSnapCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS

/// Opening or closing an iPhone Duo, or resizing an iPad window, swaps the compact and regular
/// library trees. These tests host the real root view and swap its size class.
@MainActor
final class IOSFoldContinuityTests: IOSModelTestCase {
    override func setUp() async throws {
        try await super.setUp()
        await TestKeyboard.warmUp()
    }

    func testDraftTextAndAttachmentSurviveSizeClassSwaps() async throws {
        let storage = makeComposerStorage()
        let attachment = try addInboxDraft("Fold draft", to: storage)
        let root = try RootHarness(test: self, storage: storage)

        for sizeClass in [UIUserInterfaceSizeClass.compact, .regular, .compact, .regular] {
            await root.swap(to: sizeClass)
            // This harness can't see SwiftUI's attachment strip. The text stands in for the whole
            // draft, which the new composer loads from the same store as its attachments.
            await root.expect("\(sizeClass) composer shows the draft") { root.composer?.text == "Fold draft" }
            XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID).attachments, [attachment])
            XCTAssertTrue(FileManager.default.fileExists(atPath: attachment.path), "\(sizeClass)")
        }
    }

    func testFocusedComposerKeepsDraftAndFocusAcrossSizeClassSwaps() async throws {
        let storage = makeComposerStorage()
        storage.draftStore.setText("Fold draft", for: SnipList.inboxID)
        let root = try RootHarness(test: self, storage: storage)
        await root.expect("compact composer") { root.composer?.text == "Fold draft" }
        var previous = try XCTUnwrap(root.composer)
        XCTAssertTrue(previous.becomeFirstResponder())
        await root.expect("compact composer focused") { root.composer?.isFirstResponder == true }

        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact] {
            await root.swap(to: sizeClass)
            await root.expect("\(sizeClass) composer keeps the user's focus") {
                root.composer !== previous && root.composer?.isFirstResponder == true
            }
            let input = try XCTUnwrap(root.composer)
            XCTAssertEqual(input.text, "Fold draft", "\(sizeClass)")
            previous = input
        }
    }

    func testAttachmentStagingFinishesAcrossSizeClassSwap() async throws {
        let storage = makeComposerStorage()
        storage.draftStore.setText("before ", for: SnipList.inboxID)
        let root = try RootHarness(test: self, storage: storage)
        await root.expect("compact composer") { root.composer?.text == "before " }
        let compact = try XCTUnwrap(root.composer)
        compact.selectedRange = NSRange(location: 7, length: 0)

        let started = expectation(description: "Text provider started")
        let release = DispatchSemaphore(value: 0)
        let text = NSItemProvider()
        text.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
            started.fulfill()
            DispatchQueue.global().async {
                release.wait()
                completion(Data("hello".utf8), nil)
            }
            return Progress(totalUnitCount: 1)
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        compact.paste(itemProviders: [text, NSItemProvider(object: image)])
        await fulfillment(of: [started], timeout: TestReadiness.timeout)

        await root.swap(to: .regular)
        release.signal()
        await root.expect("the staged paste reaches the regular composer") {
            root.composer !== compact && root.composer?.text == "before hello"
                && storage.draftStore.draft(for: SnipList.inboxID).attachments.count == 1
        }
        let file = try XCTUnwrap(storage.draftStore.draft(for: SnipList.inboxID).attachments.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testFailedSaveShowsItsDraftInTheComposerMountedDuringIt() async throws {
        let storage = makeComposerStorage()
        let attachment = try addInboxDraft("Unsent", to: storage)
        let root = try RootHarness(test: self, storage: storage)
        let gate = SaveGate()
        let saving = try await startSaveAndSwap(storage, root: root, gate: gate)
        XCTAssertEqual(gate.draft?.attachments, [attachment])

        gate.finish(saved: false)
        let saved = await saving.value
        XCTAssertFalse(saved)
        let restored = await TestReadiness.wait {
            root.composer?.text == "Unsent" && root.composer?.isEditable == true
        }
        XCTAssertTrue(restored, "The regular composer must show the unsent draft. \(root.diagnostics)")
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID).attachments, [attachment])
    }

    func testSavedDraftStaysOutOfTheComposerMountedDuringTheSave() async throws {
        let storage = makeComposerStorage()
        _ = try addInboxDraft("Sent", to: storage)
        let root = try RootHarness(test: self, storage: storage)
        let gate = SaveGate()
        let saving = try await startSaveAndSwap(storage, root: root, gate: gate)

        gate.finish(saved: true)
        let saved = await saving.value
        XCTAssertTrue(saved)
        let ended = await TestReadiness.wait { root.composer?.isEditable == true }
        XCTAssertTrue(ended, "The regular composer must accept typing again. \(root.diagnostics)")
        // Suspends rather than spinning the run loop, so a wrong reload queued on the main actor would run.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(root.composer?.text, "", root.diagnostics)
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID), ComposerDraft())
    }

    func testOverlappingSaveLeavesTheRunningSaveBusy() async throws {
        let storage = makeComposerStorage()
        let attachment = try addInboxDraft("In flight", to: storage)
        let root = try RootHarness(test: self, storage: storage)
        let gate = SaveGate()
        let saving = try await startSaveAndSwap(storage, root: root, gate: gate)

        for listID in [SnipList.inboxID, UUID()] {
            var created = false
            let saved = await storage.save(listID: listID) { _ in
                created = true
                return true
            }
            XCTAssertFalse(saved, "\(listID)")
            XCTAssertFalse(created, "An overlapping save must not create a snip. \(listID)")
            XCTAssertTrue(storage.isSaving, "\(listID)")
            XCTAssertEqual(storage.savingListID, SnipList.inboxID, "\(listID)")
        }
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID).text, "In flight")
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID).attachments, [attachment])
        // Suspends rather than spinning the run loop, so a wrong reload queued on the main actor would run.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(root.composer?.text, "", "The in-flight draft must stay out of the composer. \(root.diagnostics)")
        XCTAssertEqual(root.composer?.isEditable, false, "The composer must stay busy. \(root.diagnostics)")

        gate.finish(saved: true)
        let saved = await saving.value
        XCTAssertTrue(saved)
        XCTAssertFalse(storage.isSaving)
        XCTAssertNil(storage.savingListID)
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID), ComposerDraft())
    }

    func testClipboardViewOptionsSurviveOpeningTheDuo() async throws {
        let viewState = ClipboardViewState()
        let root = try RootHarness(test: self, storage: makeComposerStorage(), clipboardViewState: viewState)
        await root.session.clipboard.capture([NSItemProvider(object: "Unpinned" as NSString)])
        XCTAssertEqual(root.session.clipboard.entries.map(\.isPinned), [false])
        root.session.model.selectPage(.clipboard)
        viewState.onlyPinned = true

        await root.swap(to: .regular)
        await root.settle()
        XCTAssertEqual(root.listRowCount, 0, "The regular Clipboard must keep the Pinned filter. \(root.diagnostics)")
        viewState.onlyPinned = false
        await root.expect("the regular Clipboard follows the shared view options") { root.listRowCount == 1 }
    }

    func testSelectedPageSearchAndGatheredSnipsSurviveSizeClassSwaps() async throws {
        let root = try RootHarness(test: self, storage: makeComposerStorage())
        let model = root.session.model
        await root.expect("compact library shown") { root.composer != nil }
        for content in ["Gather me", "Leave me"] {
            let created = await model.createSnip(content: content, in: SnipList.inboxID)
            XCTAssertTrue(created)
        }
        let first = try XCTUnwrap(model.snips.first { $0.content == "Gather me" })
        let created = await model.createList(name: "Fold")
        XCTAssertTrue(created)
        let list = try XCTUnwrap(model.lists.first { $0.name == "Fold" })
        model.selectList(SnipList.inboxID)
        model.selectSnips([first.id])

        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact] {
            await root.swap(to: sizeClass)
            await root.settle()
            XCTAssertTrue(model.isSelectingSnips, "\(sizeClass)")
            XCTAssertEqual(model.selectedSnipIDs, [first.id], "\(sizeClass)")
        }
        model.endSelectingSnips()

        model.selectList(list.id)
        // Changing pages closes search, so open it once the page change has been handled.
        await root.settle()
        model.isSearchPresented = true
        model.searchText = "Gather"
        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact, .regular] {
            await root.swap(to: sizeClass)
            // This harness checks only the compact search field; the Duo UI test checks the regular layouts'.
            if sizeClass == .compact {
                await root.expect("compact search field shows the query", details: root.searchFieldDiagnostics) {
                    root.visibleSearchFieldTexts.contains("Gather")
                }
            }
            await root.settle()
            XCTAssertTrue(model.isSearchPresented, "\(sizeClass)")
            XCTAssertEqual(model.searchText, "Gather", "\(sizeClass)")
            XCTAssertEqual(model.selectedPage, .list(list.id), "\(sizeClass)")
        }
    }

    func testComposerClearsFocusWhenTheSystemRefusesIt() async throws {
        var focused = false
        let blocker = FocusKeepingTextField()
        let host = UIHostingController(rootView: ComposerTextInput(
            prompt: "Add", text: .constant("Draft"),
            isFocused: Binding(get: { focused }, set: { focused = $0 }),
            onPasteAttachments: { _, _ in }
        ))
        let window = try makeWindow(host)
        defer { window.isHidden = true }
        window.addSubview(blocker)
        XCTAssertTrue(blocker.becomeFirstResponder())

        focused = true
        host.rootView = ComposerTextInput(
            prompt: "Add", text: .constant("Draft"),
            isFocused: Binding(get: { focused }, set: { focused = $0 }),
            onPasteAttachments: { _, _ in }
        )
        host.view.layoutIfNeeded()
        let cleared = await TestReadiness.wait { !focused }
        XCTAssertTrue(cleared, "Refused focus must clear the binding. \(composerFocusDiagnostics(host, focused: focused))")
        XCTAssertTrue(blocker.isFirstResponder)
    }

    func testFilesPickerStaysPresentedAcrossSizeClassSwaps() async throws {
        let storage = makeComposerStorage()
        let root = try RootHarness(test: self, storage: storage)
        await root.expect("compact composer") { root.composer != nil }
        let request = ComposerAttachmentPickerRequest(source: .files, listID: SnipList.inboxID)
        storage.presentAttachmentPicker(request)
        await root.expect("Files picker presented") { root.presented(UIDocumentPickerViewController.self) != nil }
        let picker = try XCTUnwrap(root.presented(UIDocumentPickerViewController.self))

        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact] {
            await root.swap(to: sizeClass)
            await root.settle()
            XCTAssertEqual(storage.attachmentPicker, request, "\(sizeClass)")
            XCTAssertTrue(root.presented(UIDocumentPickerViewController.self) === picker, "\(sizeClass)")
        }
        storage.dismissAttachmentPicker()
        await root.expect("Files picker dismissed") { root.presented(UIDocumentPickerViewController.self) == nil }
    }

    func testAttachmentPreviewStaysPresentedAcrossSizeClassSwaps() async throws {
        let storage = makeComposerStorage()
        let attachment = try addInboxDraft("Preview draft", to: storage)
        let root = try RootHarness(test: self, storage: storage)
        await root.expect("compact composer") { root.composer?.text == "Preview draft" }
        // A text file opens in Quick Look; images open the full-screen viewer from the same modifier.
        let request = ComposerAttachmentPreviewRequest(url: attachment, listID: SnipList.inboxID)
        storage.presentAttachmentPreview(request)
        await root.expect("Quick Look presented") { root.presented(QLPreviewController.self) != nil }
        let preview = try XCTUnwrap(root.presented(QLPreviewController.self))

        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact] {
            await root.swap(to: sizeClass)
            await root.settle()
            XCTAssertEqual(storage.attachmentPreview, request, "\(sizeClass)")
            XCTAssertTrue(root.presented(QLPreviewController.self) === preview, "\(sizeClass)")
        }
        storage.dismissAttachmentPreview()
        await root.expect("Quick Look dismissed") { root.presented(QLPreviewController.self) == nil }
    }

    func testPickedFileStagesIntoTheListThatOpenedThePicker() async throws {
        let storage = makeComposerStorage()
        storage.draftStore.setText("Picked for Inbox", for: SnipList.inboxID)
        let root = try RootHarness(test: self, storage: storage)
        let model = root.session.model
        await root.expect("compact composer") { root.composer?.text == "Picked for Inbox" }
        let created = await model.createList(name: "Other")
        XCTAssertTrue(created)
        let other = try XCTUnwrap(model.lists.first { $0.name == "Other" })
        model.selectList(SnipList.inboxID)
        storage.presentAttachmentPicker(ComposerAttachmentPickerRequest(source: .files, listID: SnipList.inboxID))

        let picked = try makePickedFile()
        await root.swap(to: .regular)
        model.selectList(other.id)
        storage.stagePickedMedia(.success(.files([picked])), to: SnipList.inboxID, model: model)
        XCTAssertNil(storage.attachmentPicker)
        await storage.stagingTask?.value

        let staged = storage.draftStore.draft(for: SnipList.inboxID).attachments
        XCTAssertEqual(staged.map(\.lastPathComponent), ["picked.txt"])
        XCTAssertEqual(storage.draftStore.draft(for: other.id).attachments, [])
        model.selectList(SnipList.inboxID)
        // This harness can't see the attachment strip. The text shows the composer loaded the Inbox
        // draft, which holds the attachment.
        let shown = await TestReadiness.wait { root.composer?.text == "Picked for Inbox" }
        XCTAssertTrue(shown, root.diagnostics)
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID).attachments, staged)
    }

    func testFilesPickerCallbackStagesIntoTheListThatOpenedIt() async throws {
        let storage = makeComposerStorage()
        let root = try RootHarness(test: self, storage: storage)
        let model = root.session.model
        await root.expect("compact composer") { root.composer != nil }
        let created = await model.createList(name: "Other")
        XCTAssertTrue(created)
        let other = try XCTUnwrap(model.lists.first { $0.name == "Other" })
        model.selectList(SnipList.inboxID)

        try await deliverThroughFilesPicker("for-inbox.txt", openedFor: SnipList.inboxID, storage: storage, root: root) {
            await root.swap(to: .regular)
            model.selectList(other.id)
        }
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID).attachments.map(\.lastPathComponent), ["for-inbox.txt"])
        XCTAssertEqual(storage.draftStore.draft(for: other.id).attachments, [])

        // A list kept from the first request would send this file to Inbox.
        try await deliverThroughFilesPicker("for-other.txt", openedFor: other.id, storage: storage, root: root)
        XCTAssertEqual(storage.draftStore.draft(for: other.id).attachments.map(\.lastPathComponent), ["for-other.txt"])
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID).attachments.map(\.lastPathComponent), ["for-inbox.txt"])
    }

    func testComposerKeyboardYieldsToAPreviewAcrossSizeClassSwap() async throws {
        let storage = makeComposerStorage()
        let attachment = try addInboxDraft("Preview draft", to: storage)
        try await assertKeyboardYields(
            storage: storage,
            present: { storage.presentAttachmentPreview(ComposerAttachmentPreviewRequest(url: attachment, listID: SnipList.inboxID)) },
            dismiss: { storage.dismissAttachmentPreview() }
        )
    }

    func testComposerKeyboardYieldsToAFilesPickerAcrossSizeClassSwap() async throws {
        let storage = makeComposerStorage()
        storage.draftStore.setText("Picker draft", for: SnipList.inboxID)
        try await assertKeyboardYields(
            storage: storage,
            present: { storage.presentAttachmentPicker(ComposerAttachmentPickerRequest(source: .files, listID: SnipList.inboxID)) },
            dismiss: { storage.dismissAttachmentPicker() }
        )
    }

    /// The camera can't redraw for a new size, so a swap closes it. Files, Photos, and a preview stay open.
    /// This storage-level test runs everywhere; `testRootClosesTheCameraWhenItSwapsLayouts` covers the
    /// root's wiring where a camera exists.
    func testLayoutSwapClosesOnlyTheCameraAndKeepsTheDraft() throws {
        let storage = makeComposerStorage()
        let attachment = try addInboxDraft("Camera draft", to: storage)
        let draft = storage.draftStore.draft(for: SnipList.inboxID)

        storage.presentAttachmentPicker(ComposerAttachmentPickerRequest(source: .camera, listID: SnipList.inboxID))
        storage.layoutDidSwap()
        XCTAssertNil(storage.attachmentPicker, "A layout swap must close the camera")
        XCTAssertNil(storage.stagingTask)
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID), draft)

        for source in [AttachmentSource.files, .photos] {
            let request = ComposerAttachmentPickerRequest(source: source, listID: SnipList.inboxID)
            storage.presentAttachmentPicker(request)
            storage.layoutDidSwap()
            XCTAssertEqual(storage.attachmentPicker, request, "\(source)")
        }
        storage.dismissAttachmentPicker()
        let preview = ComposerAttachmentPreviewRequest(url: attachment, listID: SnipList.inboxID)
        storage.presentAttachmentPreview(preview)
        storage.layoutDidSwap()
        XCTAssertEqual(storage.attachmentPreview, preview)
        XCTAssertNil(storage.stagingTask)
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID), draft)
    }

    /// Swaps the real root with the camera up. Presenting the camera raises where
    /// `isSourceTypeAvailable(.camera)` is false, as on many iPhone simulators and CI, so it skips there;
    /// the iPhone Duo simulator has a camera.
    func testRootClosesTheCameraWhenItSwapsLayouts() async throws {
        try XCTSkipUnless(UIImagePickerController.isSourceTypeAvailable(.camera), "This simulator has no camera.")
        let storage = makeComposerStorage()
        _ = try addInboxDraft("Camera draft", to: storage)
        let draft = storage.draftStore.draft(for: SnipList.inboxID)
        let root = try RootHarness(test: self, storage: storage)
        await root.expect("compact composer") { root.composer?.text == "Camera draft" }
        let request = ComposerAttachmentPickerRequest(source: .camera, listID: SnipList.inboxID)
        storage.presentAttachmentPicker(request)
        await root.expect("camera presented") { root.presented(UIImagePickerController.self) != nil }

        root.swapInOnePass(to: .regular)
        XCTAssertTrue(root.isRegular)
        XCTAssertEqual(
            storage.attachmentPicker?.source, .camera,
            "The camera must stay up until the window has turned; closing it mid-swap leaves the app sideways"
        )
        await root.settle()
        XCTAssertNil(storage.attachmentPicker, "The root's layout swap must close the camera")
        await root.expect("camera dismissed") { root.presented(UIImagePickerController.self) == nil }
        XCTAssertNil(storage.stagingTask)
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID), draft)

        // Presentation state must still follow the request after the swap's dismissal.
        storage.presentAttachmentPicker(request)
        await root.expect("camera presented again") { root.presented(UIImagePickerController.self) != nil }
        storage.dismissAttachmentPicker()
        await root.expect("camera dismissed again") { root.presented(UIImagePickerController.self) == nil }
    }

    /// A swap remounts the edit composer, but its camera presents from the root: the cover stays up and
    /// the camera inside is rebuilt for the new size. Skips where the simulator has no camera.
    func testRootKeepsTheEditorCameraUpAndRebuildsItWhenItSwapsLayouts() async throws {
        try XCTSkipUnless(UIImagePickerController.isSourceTypeAvailable(.camera), "This simulator has no camera.")
        let root = try RootHarness(test: self, storage: makeComposerStorage())
        let model = root.session.model
        await root.expect("compact library shown") { root.composer != nil }
        let created = await model.createSnip(content: "Saved", in: SnipList.inboxID)
        XCTAssertTrue(created)
        let snip = try XCTUnwrap(model.snips.first { $0.content == "Saved" })
        XCTAssertTrue(model.beginInlineSnipEdit(snip))
        let draft = try XCTUnwrap(model.snipEditorDraft)
        draft.content = "Saved, edited"
        draft.presentAttachmentPicker(.camera)
        await root.expect("camera presented") { root.presented(UIImagePickerController.self) != nil }

        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact] {
            let cover = root.presentedCover
            let camera = root.presented(UIImagePickerController.self)
            let identity = draft.cameraIdentity
            root.swapInOnePass(to: sizeClass)
            XCTAssertEqual(root.isRegular, sizeClass == .regular)
            XCTAssertEqual(draft.cameraIdentity, identity, "\(sizeClass): the camera must wait until the window has turned")
            await root.expect("\(sizeClass) camera rebuilt") {
                root.presented(UIImagePickerController.self).map { $0 !== camera } ?? false
            }
            XCTAssertTrue(root.presentedCover === cover, "\(sizeClass): the cover must stay up through the swap")
            XCTAssertTrue(model.snipEditorDraft === draft, "\(sizeClass)")
            XCTAssertEqual(draft.presentedPicker, .camera, "\(sizeClass)")
            XCTAssertEqual(draft.content, "Saved, edited", "\(sizeClass)")
        }

        // The rebuilt camera still delivers its photo to the draft.
        let camera = try XCTUnwrap(root.presented(UIImagePickerController.self))
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }
        let delegate = try XCTUnwrap(camera.delegate, "The rebuilt camera must keep its delegate")
        let delivered: Void? = delegate.imagePickerController?(camera, didFinishPickingMediaWithInfo: [.originalImage: photo])
        XCTAssertNotNil(delivered, "The camera's delegate must take a captured photo")
        await root.expect("camera dismissed") { root.presented(UIImagePickerController.self) == nil }
        await root.expect("photo staged") { draft.attachments.count == 1 && !draft.isStaging }
        XCTAssertEqual(draft.content, "Saved, edited")
    }

    /// A swap remounts the edit composer, but its Files picker presents from the root: the same picker stays
    /// up, and its cancel still reaches the draft.
    func testRootKeepsTheEditorFilesPickerUpAcrossSizeClassSwaps() async throws {
        let root = try RootHarness(test: self, storage: makeComposerStorage())
        let model = root.session.model
        await root.expect("compact library shown") { root.composer != nil }
        let draft = try await beginEditingSavedSnip(in: model)
        draft.presentAttachmentPicker(.files)
        await root.expect("Files picker presented") { root.presented(UIDocumentPickerViewController.self) != nil }
        let picker = try XCTUnwrap(root.presented(UIDocumentPickerViewController.self))

        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact] {
            await root.swap(to: sizeClass)
            await root.settle()
            XCTAssertEqual(draft.presentedPicker, .files, "\(sizeClass)")
            XCTAssertTrue(root.presented(UIDocumentPickerViewController.self) === picker, "\(sizeClass)")
        }

        let delegate = try XCTUnwrap(picker.delegate, "SwiftUI's file importer must set the picker's delegate")
        // Mirrors UIKit, which dismisses the picker before it reports the cancel.
        picker.dismiss(animated: false)
        await root.expect("Files picker dismissed") { root.presented(UIDocumentPickerViewController.self) == nil }
        delegate.documentPickerWasCancelled?(picker)
        await root.expect("editor usable after the cancel") { draft.presentedPicker == nil && draft.canDismiss }

        // A pick through the root's picker still reaches the draft, here replacing one attachment.
        draft.stageMedia(.files([try makePickedFile(named: "first.txt")]), using: model)
        await root.expect("first file staged") { draft.attachments.count == 1 && !draft.isStaging }
        draft.presentAttachmentPicker(.files, replacing: draft.attachments[0].id)
        await root.expect("replacing picker presented") { root.presented(UIDocumentPickerViewController.self) != nil }
        let replacing = try XCTUnwrap(root.presented(UIDocumentPickerViewController.self))
        XCTAssertFalse(replacing.allowsMultipleSelection)
        let replacingDelegate = try XCTUnwrap(replacing.delegate)
        replacing.dismiss(animated: false)
        await root.expect("replacing picker dismissed") { root.presented(UIDocumentPickerViewController.self) == nil }
        replacingDelegate.documentPicker?(replacing, didPickDocumentsAt: [try makePickedFile(named: "second.txt")])
        await root.expect("file replaced") {
            draft.attachments.map(\.fileName) == ["second.txt"] && !draft.isStaging && draft.canDismiss
        }
    }

    /// UIKit closes the Files picker before it delivers, so another snip's edit can open in between. The file
    /// belongs to the snip that opened the picker, whose edit has ended, so nothing stages.
    func testEditorFilesResultStaysWithTheDraftThatOpenedIt() async throws {
        let root = try RootHarness(test: self, storage: makeComposerStorage())
        let model = root.session.model
        await root.expect("compact library shown") { root.composer != nil }
        let opener = try await beginEditingSavedSnip(in: model)
        opener.presentAttachmentPicker(.files)
        await root.expect("Files picker presented") { root.presented(UIDocumentPickerViewController.self) != nil }
        let picker = try XCTUnwrap(root.presented(UIDocumentPickerViewController.self))
        let delegate = try XCTUnwrap(picker.delegate)
        picker.dismiss(animated: false)
        await root.expect("Files picker dismissed") { root.presented(UIDocumentPickerViewController.self) == nil }
        // As the picker's binding does when it closes, before the result arrives.
        opener.dismissAttachmentPicker(.files)

        let created = await model.createSnip(content: "Other", in: SnipList.inboxID)
        XCTAssertTrue(created)
        let other = try XCTUnwrap(model.snips.first { $0.content == "Other" })
        XCTAssertTrue(model.beginInlineSnipEdit(other))
        let next = try XCTUnwrap(model.snipEditorDraft)
        XCTAssertFalse(next === opener)

        delegate.documentPicker?(picker, didPickDocumentsAt: [try makePickedFile()])
        await root.settle()
        XCTAssertEqual(next.attachments, [])
        XCTAssertFalse(next.isStaging)
        XCTAssertEqual(opener.attachments, [])
    }

    /// The saved snip's image preview presents from the root too, so a swap keeps the same cover up instead of
    /// presenting it again for the panel the app is leaving.
    func testRootKeepsTheEditorPreviewUpAcrossSizeClassSwaps() async throws {
        let root = try RootHarness(test: self, storage: makeComposerStorage())
        let model = root.session.model
        await root.expect("compact library shown") { root.composer != nil }
        let draft = try await beginEditingSavedSnip(in: model)
        draft.stageMedia(.files([try makePickedImage()]), using: model)
        await root.expect("image staged") { draft.attachments.count == 1 && !draft.isStaging }
        draft.previewAttachment(draft.attachments[0], using: model)
        await root.expect("image preview presented") { draft.previewURL != nil && root.presentedCover != nil }
        let cover = try XCTUnwrap(root.presentedCover)

        for sizeClass in [UIUserInterfaceSizeClass.regular, .compact] {
            await root.swap(to: sizeClass)
            await root.settle()
            XCTAssertNotNil(draft.previewURL, "\(sizeClass)")
            XCTAssertTrue(root.presentedCover === cover, "\(sizeClass): the preview must stay up through the swap")
        }

        draft.dismissAttachmentPreview()
        await root.expect("image preview dismissed") { root.presentedCover == nil }
        XCTAssertTrue(draft.canDismiss)
    }

    func testCancelledPickerClearsItsRequestAndStagesNothing() {
        let storage = makeComposerStorage()
        let model = makeModel(library: ModelTestLibrary())
        storage.presentAttachmentPicker(ComposerAttachmentPickerRequest(source: .photos, listID: SnipList.inboxID))

        storage.stagePickedMedia(.failure(CocoaError(.userCancelled)), to: SnipList.inboxID, model: model)

        XCTAssertNil(storage.attachmentPicker)
        XCTAssertNil(storage.stagingTask)
        XCTAssertEqual(storage.draftStore.draft(for: SnipList.inboxID), ComposerDraft())
        XCTAssertNil(model.latestFailure)
    }

    /// Holds a save of the Inbox draft in `gate` while the compact composer is replaced by a regular one.
    private func startSaveAndSwap(
        _ storage: CompactComposerStorage, root: RootHarness, gate: SaveGate
    ) async throws -> Task<Bool, Never> {
        let draft = storage.draftStore.draft(for: SnipList.inboxID).text
        await root.expect("compact composer") { root.composer?.text == draft }
        let compact = try XCTUnwrap(root.composer)
        let saving = Task { await storage.save(listID: SnipList.inboxID, create: gate.create) }
        // The save runs on the main actor, so the test must suspend, not spin the run loop, to let it start.
        let started = await TestReadiness.wait { gate.draft != nil }
        XCTAssertTrue(started, "The save must start and wait in the gate.")
        XCTAssertEqual(gate.draft?.text, draft)
        await root.swap(to: .regular)
        await root.expect("regular composer mounted mid-save") {
            root.composer !== compact && root.composer?.text == "" && root.composer?.isEditable == false
        }
        return saving
    }

    /// Returns the draft's attachment, a staged file.
    private func addInboxDraft(_ text: String, to storage: CompactComposerStorage) throws -> URL {
        let attachment = storage.stagingDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("fold-attachment.txt")
        try FileManager.default.createDirectory(
            at: attachment.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("attached".utf8).write(to: attachment)
        storage.draftStore.setText(text, for: SnipList.inboxID)
        storage.draftStore.addTemporary(attachment, to: SnipList.inboxID)
        return attachment
    }

    /// Focuses the compact composer, presents, swaps to regular, then dismisses. The composer the swap
    /// mounts must leave the keyboard to the presentation, then take focus back once it closes.
    private func assertKeyboardYields(
        storage: CompactComposerStorage, present: () -> Void, dismiss: () -> Void
    ) async throws {
        let root = try RootHarness(test: self, storage: storage)
        await root.expect("compact composer") { root.composer != nil }
        let compact = try XCTUnwrap(root.composer)
        XCTAssertTrue(compact.becomeFirstResponder())
        await root.expect("compact composer focused") { root.composer?.isFirstResponder == true }

        present()
        // A system-style resign under the presentation must not clear the user's focus.
        compact.resignFirstResponder()
        await root.expect("compact composer yields the keyboard") { compact.isFirstResponder == false }
        // The resign reports focus loss from a queued block that skips a field no longer in a window,
        // so let it run before the swap removes this one. The setter guard is what must discard it.
        await root.settle()
        await root.swap(to: .regular)
        await root.settle()
        let regular = try XCTUnwrap(root.composer)
        XCTAssertFalse(regular === compact, root.diagnostics)
        XCTAssertFalse(regular.isFirstResponder, "The mounted composer took the keyboard under the presentation. \(root.diagnostics)")

        dismiss()
        await root.expect("regular composer takes focus back") { regular.isFirstResponder }
    }

    /// Opens the Files picker for `listID`, runs `meanwhile`, then picks `fileName` through the presented
    /// picker's delegate, so SwiftUI's own completion delivers it.
    private func deliverThroughFilesPicker(
        _ fileName: String, openedFor listID: UUID, storage: CompactComposerStorage, root: RootHarness,
        meanwhile: () async -> Void = {}
    ) async throws {
        storage.presentAttachmentPicker(ComposerAttachmentPickerRequest(source: .files, listID: listID))
        let opened = await TestReadiness.wait { root.presented(UIDocumentPickerViewController.self) != nil }
        XCTAssertTrue(opened, "The Files picker must open")
        let picker = try XCTUnwrap(root.presented(UIDocumentPickerViewController.self))
        await meanwhile()
        let delegate = try XCTUnwrap(picker.delegate, "SwiftUI's file importer must set the picker's delegate")
        let file = try makePickedFile(named: fileName)
        // Mirrors UIKit, which dismisses the picker before it calls the delegate.
        picker.dismiss(animated: false)
        let dismissed = await TestReadiness.wait { root.presented(UIDocumentPickerViewController.self) == nil }
        XCTAssertTrue(dismissed, "The Files picker must close before it delivers")
        let delivered: Void? = delegate.documentPicker?(picker, didPickDocumentsAt: [file])
        XCTAssertNotNil(delivered, "The picker's delegate must handle picked documents")
        let staged = await TestReadiness.wait {
            storage.attachmentPicker == nil && storage.stagingTask == nil
                && storage.draftStore.draft(for: listID).attachments.contains { $0.lastPathComponent == fileName }
        }
        XCTAssertTrue(staged, "\(fileName) must stage into its list and clear the request")
        let closed = await TestReadiness.wait { root.presented(UIDocumentPickerViewController.self) == nil }
        XCTAssertTrue(closed, "The Files picker must close")
    }

    private func beginEditingSavedSnip(in model: IOSAppModel) async throws -> SnipEditorDraft {
        let created = await model.createSnip(content: "Saved", in: SnipList.inboxID)
        XCTAssertTrue(created)
        let snip = try XCTUnwrap(model.snips.first { $0.content == "Saved" })
        XCTAssertTrue(model.beginInlineSnipEdit(snip))
        return try XCTUnwrap(model.snipEditorDraft)
    }

    /// A still image, which previews in the full-screen viewer rather than Quick Look.
    private func makePickedImage() throws -> URL {
        let file = try makePickedFile(named: "picked.png")
        let png = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 16)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
        }
        try png.write(to: file)
        return file
    }

    /// A file outside the staging directory, as the Files picker returns.
    private func makePickedFile(named fileName: String = "picked.txt") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(fileName)
        try Data("picked".utf8).write(to: file)
        return file
    }

    private func makeComposerStorage() -> CompactComposerStorage {
        let suite = "fold-continuity-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return CompactComposerStorage(defaults: defaults)
    }
}

/// Stands in for creating the snip, and holds the save until the test finishes it.
@MainActor
private final class SaveGate {
    private(set) var draft: ComposerDraft?
    private var outcome: Bool?
    private var result: CheckedContinuation<Bool, Never>?

    func create(_ draft: ComposerDraft) async -> Bool {
        self.draft = draft
        if let outcome { return outcome }
        return await withCheckedContinuation { result = $0 }
    }

    /// Also answers a save that starts late, so a failed wait can't leave the test hanging.
    func finish(saved: Bool) {
        outcome = saved
        result?.resume(returning: saved)
        result = nil
    }
}

private final class FocusKeepingTextField: UITextField {
    override var canResignFirstResponder: Bool { false }
}

@MainActor
private func makeWindow(_ host: UIViewController) throws -> UIWindow {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    host.view.layoutIfNeeded()
    return window
}

@MainActor
private final class RootHarness {
    let session: IOSAppSession
    private let host: UIHostingController<IOSAppRootView>
    private let window: UIWindow
    private let storage: CompactComposerStorage

    init(
        test: IOSFoldContinuityTests, storage: CompactComposerStorage, library: ModelTestLibrary = ModelTestLibrary(),
        clipboardViewState: ClipboardViewState = ClipboardViewState()
    ) throws {
        session = IOSAppSession(library: library)
        self.storage = storage
        host = UIHostingController(rootView: IOSAppRootView(
            session: session, composerStorage: storage, clipboardViewState: clipboardViewState
        ))
        host.traitOverrides.horizontalSizeClass = .compact
        window = try makeWindow(host)
        test.addTeardownBlock { @MainActor [self] in await close() }
    }

    /// Ends this test's presentations and takes its view tree out of the window, then keeps the views
    /// alive briefly so work already queued for them runs before they're freed.
    private func close() async {
        // Clear SwiftUI's requests first, so a test that failed mid-presentation isn't presented again.
        storage.dismissAttachmentPicker()
        storage.dismissAttachmentPreview()
        if let draft = session.model.snipEditorDraft { session.model.finishInlineSnipEdit(draft) }
        if host.presentedViewController != nil {
            host.dismiss(animated: false)
            await expect("presentations end before teardown") { host.presentedViewController == nil }
        }
        window.isHidden = true
        window.rootViewController = nil
        try? await Task.sleep(for: .milliseconds(100))
    }

    func swap(to sizeClass: UIUserInterfaceSizeClass, file: StaticString = #filePath, line: UInt = #line) async {
        swapInOnePass(to: sizeClass)
        await expect("\(sizeClass) tree mounted", file: file, line: line) { self.isRegular == (sizeClass == .regular) }
    }

    /// Swaps trees within one layout pass, without yielding to the main queue, as UIKit's scene update
    /// does when a Duo folds.
    func swapInOnePass(to sizeClass: UIUserInterfaceSizeClass) {
        host.traitOverrides.horizontalSizeClass = sizeClass
        host.updateTraitsIfNeeded()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
    }

    // An async test runs as a job on the main queue. Spinning the run loop there (`XCTWaiter.wait`,
    // `RunLoop.run`) can't drain that queue, so SwiftUI and UIKit work queued on it never runs and the
    // wait hangs. Harness waits suspend instead, so every test that uses the harness is async.

    /// Gives teardown callbacks, deferred focus, and presentation updates time to run.
    func settle() async {
        try? await Task.sleep(for: .seconds(1))
    }

    /// Fails with `description` and `details` (the harness diagnostics by default) unless `condition`
    /// holds within `TestReadiness.timeout`.
    func expect(
        _ description: String, details: @autoclosure () -> String? = nil,
        file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool
    ) async {
        guard await !TestReadiness.wait(until: { condition() }) else { return }
        XCTFail("Timed out: \(description). \(details() ?? diagnostics)", file: file, line: line)
    }

    var diagnostics: String {
        let composers = allViews(ComposerTextView.self).map {
            "text=\($0.text ?? "nil") window=\($0.window != nil) hidden=\($0.isHidden) frame=\($0.frame)"
        }
        return "regular=\(isRegular) composers=\(composers) windowFrame=\(window.frame)"
    }

    /// Read from the host's own views: a full-screen cover, such as the camera, takes them out of the window.
    var isRegular: Bool {
        // The compact tree pages lists through `ListPagePanObserver`; the rail has none.
        first(UINavigationController.self, in: host) != nil
            && allViews(ListPagePanObserver.AttachmentView.self, in: host.view).isEmpty
    }

    var presentedCover: UIViewController? { host.presentedViewController }

    /// A controller the root presents, such as a system picker, or one anywhere inside a presented container,
    /// as a full-screen cover nests its content.
    func presented<Controller: UIViewController>(_ type: Controller.Type) -> Controller? {
        func search(_ controller: UIViewController) -> Controller? {
            (controller as? Controller) ?? controller.children.lazy.compactMap(search).first
        }
        var next = host.presentedViewController
        while let controller = next {
            if let match = search(controller) { return match }
            next = controller.presentedViewController
        }
        return nil
    }

    var composer: ComposerTextView? {
        allViews(ComposerTextView.self).first { $0.window != nil && !$0.isHidden }
    }

    /// Rows in the mounted lists. On the regular tree's Clipboard page, these are its entries.
    var listRowCount: Int {
        allViews(UICollectionView.self).filter { $0.window != nil && !$0.isHidden }.reduce(0) { count, list in
            count + (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
        }
    }

    var visibleSearchFieldTexts: [String] {
        allViews(UISearchTextField.self).filter { $0.window != nil && !$0.isHidden && $0.alpha > 0 }.map { $0.text ?? "" }
    }

    var searchFieldDiagnostics: String {
        allViews(UISearchTextField.self).map {
            "text=\($0.text ?? "nil") window=\($0.window != nil) hidden=\($0.isHidden) alpha=\($0.alpha) frame=\($0.convert($0.bounds, to: nil)) first=\($0.isFirstResponder)"
        }.joined(separator: "; ")
    }

    private func allViews<View: UIView>(_ type: View.Type, in root: UIView? = nil) -> [View] {
        func search(_ view: UIView) -> [View] {
            ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap(search)
        }
        return search(root ?? window)
    }

    private func first<Controller: UIViewController>(_ type: Controller.Type, in controller: UIViewController) -> Controller? {
        if let match = controller as? Controller, match.viewIfLoaded?.isDescendant(of: host.view) == true { return match }
        return controller.children.lazy.compactMap { self.first(type, in: $0) }.first
    }
}
