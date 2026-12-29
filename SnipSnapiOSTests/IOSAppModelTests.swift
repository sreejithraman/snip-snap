import Observation
import ImageIO
import SnipSnapCore
import SnipSnapCloud
import SnipSnapPersistence
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS

@MainActor
final class IOSAppModelTests: IOSModelTestCase {
    func testSyncASaveSchedulesStartsWithoutTheSavesCopyReporter() async throws {
        let handler = HeldAttachmentStatusHandler()
        let model = IOSAppModel(library: ModelTestLibrary(), librarySync: handler, attachmentHandler: handler)
        await model.load()

        let saved = await AttachmentCopyProgress.$report.withValue({ _ in }) {
            await model.createSnip(content: "Synced", in: SnipList.inboxID)
        }

        XCTAssertTrue(saved)
        let scheduled = await TestReadiness.wait(timeout: 2) { await handler.schedules > 0 }
        XCTAssertTrue(scheduled)
        let carried = await handler.schedulesWithCopyReporter
        XCTAssertEqual(carried, 0, "Upload copies the sync makes stay out of the pending row's ring")
    }

    func testSendFinishesBeforeAttachmentStatusReadIsReleased() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("snips.json")
        let library = try JSONSnipLibrary(fileURL: storeURL)
        let handler = HeldAttachmentStatusHandler()
        let model = IOSAppModel(library: library, librarySync: handler, attachmentHandler: handler)
        await model.load()
        await handler.holdNextRead()
        var result: Bool?
        let sending = Task {
            result = await model.createSnip(content: "Send locally", in: SnipList.inboxID)
        }
        let held = await TestReadiness.wait(timeout: 2) { await handler.isReadHeld }
        XCTAssertTrue(held)
        let finished = await TestReadiness.wait(timeout: 2) { result != nil }
        XCTAssertTrue(finished, "Send must return its local result before status is released")
        XCTAssertEqual(result, true)
        XCTAssertEqual(model.snips.map(\.content), ["Send locally"])
        XCTAssertEqual(model.selectedSnipID, model.snips.first?.id)
        let saved = try await JSONSnipLibrary(fileURL: storeURL).checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(saved.snips.map(\.content), ["Send locally"])
        XCTAssertNil(model.errorMessage)
        await handler.releaseRead()
        await sending.value
        let explicitSyncs = await handler.explicitSyncs
        XCTAssertEqual(explicitSyncs, 0)
    }

    func testLibraryReplacementRejectsHeldAttachmentStatusFromPreviousStore() async throws {
        for scope in [SnipRecoveryScope?.none, SnipRecoveryScope("another-account")] {
            let id = UUID()
            let old = Snip(content: "Old collection", origin: .quickEntry)
            let current = Snip(content: "Current collection", origin: .quickEntry)
            let handler = HeldAttachmentStatusHandler(states: [id: .failed])
            let model = IOSAppModel(library: ModelTestLibrary(snips: [old]), attachmentHandler: handler)
            await model.load()
            await handler.holdNextRead()
            let refresh = Task { await model.load() }
            let held = await TestReadiness.wait(timeout: 2) { await handler.isReadHeld }
            XCTAssertTrue(held)
            await handler.setLocalOnly()
            var replaced = false
            let replacement = Task {
                await model.replaceLibrary(ModelTestLibrary(snips: [current]), recoveryScope: scope)
                replaced = true
            }
            let finished = await TestReadiness.wait(timeout: 2) { replaced }
            XCTAssertTrue(finished, "Replacement must not wait for a presentation read")
            await handler.releaseRead()
            await refresh.value
            await replacement.value
            XCTAssertEqual(model.snips.map(\.content), ["Current collection"])
            XCTAssertFalse(model.isCloudSyncActive)
            XCTAssertEqual(model.attachmentTransferState(for: id), .waiting)
        }
    }

    func testAFailedLoadRefreshesNoAttachmentsAndHidesOnlyAnotherAccountsSnips() async {
        let snip = Snip(content: "Kept", origin: .quickEntry)
        let library = ModelTestLibrary(snips: [snip])
        let handler = IOSCloudSyncHandlerProbe(states: [:])
        let scope = SnipRecoveryScope("account-a")
        var published: [[SnipList]] = []
        let model = IOSAppModel(
            library: library, recoveryScope: scope, attachmentHandler: handler,
            publishShareDestinations: { published.append($0) }
        )
        await model.load()
        let reads = await handler.activeReads()
        XCTAssertGreaterThan(reads, 0)
        XCTAssertEqual(published.count, 1)

        await library.setUnreadable(true)
        await model.load()
        XCTAssertEqual(model.errorMessage, SnipLibraryError.storeUnavailable.localizedDescription)
        await model.replaceLibrary(library, recoveryScope: scope)
        XCTAssertEqual(model.snips, [snip])
        await model.replaceLibrary(library, recoveryScope: SnipRecoveryScope("account-b"), sameAccount: true)
        XCTAssertEqual(model.snips, [snip])
        await model.replaceLibrary(library, recoveryScope: SnipRecoveryScope("account-c"))
        XCTAssertEqual(model.snips, [])
        let readsWhileUnreadable = await handler.activeReads()
        XCTAssertEqual(readsWhileUnreadable, reads)
        XCTAssertEqual(published.count, 1)

        await library.setUnreadable(false)
        await model.load()
        XCTAssertEqual(model.snips, [snip])
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(published.count, 2)
    }

    func testOnlyACancelledLoadHidesItsFailure() async {
        let library = ModelTestLibrary()
        let model = IOSAppModel(library: library)
        await library.failReads(with: CancellationError())

        let cancelled = Task { await model.load() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(model.errorMessage)

        await model.load()
        XCTAssertEqual(model.errorMessage, SnipLibraryError.invalidStore.localizedDescription)
    }

    func testASavedRecoveryChoiceSucceedsWhenTheLibraryCannotBeReadAgain() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Recovered", origin: .quickEntry), conflictingFields: [.text]
        )
        let library = ModelTestLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: [recovered]))
        let syncRequested = expectation(description: "The saved choice requests one sync")
        let model = IOSAppModel(
            library: library, recoveryScope: SnipRecoveryScope("cloud"),
            librarySync: IOSCloudSyncHandlerProbe(states: [:], onSchedule: { syncRequested.fulfill() })
        )
        await model.load()
        await library.setUnreadable(true)

        let resolved = await model.resolveRecovery(recovered.id, choice: .keepCurrent)

        XCTAssertTrue(resolved)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.snips, [current])
        XCTAssertEqual(model.recoverySnapshot, .empty)
        let choices = await library.resolutionChoices()
        XCTAssertEqual(choices, [.keepCurrent])
        await fulfillment(of: [syncRequested], timeout: TestReadiness.timeout)
    }

    func testAnUnsavedRecoveryChoiceKeepsItsErrorWhenTheLibraryAlsoCannotBeRead() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Recovered", origin: .quickEntry), conflictingFields: [.text]
        )
        let library = ModelTestLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: [recovered]))
        let model = IOSAppModel(library: library, recoveryScope: SnipRecoveryScope("cloud"))
        await model.load()
        await library.failNextRecoveryChoice()
        await library.setUnreadable(true)

        let failed = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertFalse(failed)
        await library.setUnreadable(false)
        await model.load()

        XCTAssertEqual(model.failure?.operation, "recovery.resolve")
        XCTAssertEqual(model.recoverySnapshot.pendingSnips, [recovered])

        let retried = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertTrue(retried)
        XCTAssertNil(model.errorMessage)
    }

    func testSavingAnotherRecoveryChoiceKeepsTheUnsavedOnesError() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = ["First", "Second"].map {
            RecoveredSnip(
                id: UUID(), currentSnipID: current.id,
                recovered: Snip(content: $0, origin: .quickEntry), conflictingFields: [.text]
            )
        }
        let library = ModelTestLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: recovered))
        let model = IOSAppModel(library: library, recoveryScope: SnipRecoveryScope("account-a"))
        await model.load()
        await library.failNextRecoveryChoice()
        _ = await model.resolveRecovery(recovered[0].id, choice: .keepCurrent)

        let other = await model.resolveRecovery(recovered[1].id, choice: .keepCurrent)
        XCTAssertTrue(other)
        XCTAssertEqual(model.recoverySnapshot.pendingSnips, [recovered[0]])
        XCTAssertEqual(model.failure?.operation, "recovery.resolve")

        let retried = await model.resolveRecovery(recovered[0].id, choice: .keepCurrent)
        XCTAssertTrue(retried)
        XCTAssertNil(model.failure)
    }

    func testAnUnsavedRecoveryChoiceDoesNotHideAnotherAccountsUnreadableLibrary() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = ["First", "Second"].map {
            RecoveredSnip(
                id: UUID(), currentSnipID: current.id,
                recovered: Snip(content: $0, origin: .quickEntry), conflictingFields: [.text]
            )
        }
        let library = ModelTestLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: recovered))
        let model = IOSAppModel(library: library, recoveryScope: SnipRecoveryScope("account-a"))
        await model.load()
        await library.failNextRecoveryChoice()
        _ = await model.resolveRecovery(recovered[0].id, choice: .keepCurrent)
        XCTAssertEqual(model.failure?.operation, "recovery.resolve")
        let other = ModelTestLibrary()
        await other.setUnreadable(true)

        await model.replaceLibrary(other, recoveryScope: SnipRecoveryScope("account-b"))

        XCTAssertEqual(model.failure?.operation, "library.load")
    }

    func testClosingTheRecoveryReviewShowsThatTheLibraryCannotBeRead() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Recovered", origin: .quickEntry), conflictingFields: [.text]
        )
        let library = ModelTestLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: [recovered]))
        let model = IOSAppModel(library: library, recoveryScope: SnipRecoveryScope("cloud"))
        await model.load()
        await library.failNextRecoveryChoice()
        await library.setUnreadable(true)
        _ = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertEqual(model.failure?.operation, "recovery.resolve")

        await model.endRecoveryReview()
        XCTAssertEqual(model.failure?.operation, "library.load")

        await library.setUnreadable(false)
        await model.load()
        XCTAssertNil(model.failure)
    }

    func testClosingTheRecoveryReviewDuringAFailingSaveShowsThatTheLibraryCannotBeRead() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Recovered", origin: .quickEntry), conflictingFields: [.text]
        )
        let library = ModelTestLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: [recovered]))
        let model = IOSAppModel(library: library, recoveryScope: SnipRecoveryScope("cloud"))
        await model.load()
        await library.failNextRecoveryChoice()
        await library.suspendNextCommand()
        let saving = Task { await model.resolveRecovery(recovered.id, choice: .keepCurrent) }
        await library.waitUntilFirstCommandStarts()
        await library.setUnreadable(true)

        var isClosing = false
        let closing = Task {
            isClosing = true
            await model.endRecoveryReview()
        }
        let closed = await TestReadiness.wait(timeout: 2) { isClosing }
        XCTAssertTrue(closed)
        await library.resumeFirstCommand()
        let saved = await saving.value
        await closing.value

        XCTAssertFalse(saved)
        XCTAssertEqual(model.failure?.operation, "library.load")
    }

    func testCreateFailureNamesAddWithoutRecordingDraftText() async {
        let diagnostics = IOSDiagnosticRecorderProbe()
        let model = IOSAppModel(library: JSONSnipLibrary.unavailable(), diagnostics: diagnostics.recorder)

        let saved = await model.createSnip(content: "Private draft text", in: SnipList.inboxID)

        XCTAssertFalse(saved)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(diagnostics.events.count, 1)
        XCTAssertEqual(diagnostics.events.first?.operation, "snip.add")
        XCTAssertEqual(diagnostics.events.first?.errorCode, "library.storeUnavailable")
        XCTAssertFalse(diagnostics.events.first?.line.contains("Private") ?? true)
    }

    func testEditFailureNamesUpdateAndKeepsThePresentedError() async {
        let diagnostics = IOSDiagnosticRecorderProbe()
        let model = IOSAppModel(library: JSONSnipLibrary.unavailable(), diagnostics: diagnostics.recorder)
        let snip = Snip(content: "Private original text", origin: .quickEntry)

        let updated = await model.editSnip(snip, content: "Private edited text")

        XCTAssertFalse(updated)
        XCTAssertEqual(model.errorMessage, SnipLibraryError.storeUnavailable.localizedDescription)
        XCTAssertEqual(diagnostics.events.count, 1)
        XCTAssertEqual(diagnostics.events.first?.operation, "snip.update")
        XCTAssertEqual(diagnostics.events.first?.errorCode, "library.storeUnavailable")
        XCTAssertFalse(diagnostics.events.first?.line.contains("Private") ?? true)
    }

    func testDeleteFailureNamesDeleteOnce() async {
        let diagnostics = IOSDiagnosticRecorderProbe()
        let snip = Snip(content: "Private deleted text", origin: .quickEntry)
        let model = IOSAppModel(
            library: ModelTestLibrary(snips: [snip], failsDeletion: true),
            diagnostics: diagnostics.recorder)
        await model.load()

        let deleted = await model.deleteSnip(id: snip.id)

        XCTAssertFalse(deleted)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(diagnostics.events.count, 1)
        XCTAssertEqual(diagnostics.events.first?.operation, "snip.delete")
        XCTAssertEqual(diagnostics.events.first?.errorCode, "library.snipNotFound")
        XCTAssertFalse(diagnostics.events.first?.line.contains("Private") ?? true)
    }

    func testUnsupportedListIconShowsTheListInitialAndInboxKeepsItsIcon() {
        let list = SnipList(id: UUID(), name: "Future", systemImage: "snipsnap.future-symbol", position: 1)

        XCTAssertEqual(list.displayMark, .letters("F"))
        XCTAssertEqual(SnipList.inbox.displayMark, .icon(SnipList.inbox.systemImage))
    }

    func testControlTintUsesTheMonochromeActionPair() throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let tint = UIColor(SnipSnapTheme.controlTint).resolvedColor(with: traits)
            let label = UIColor(SnipSnapTheme.actionLabel).resolvedColor(with: traits)
            var tintRed: CGFloat = 0
            var tintGreen: CGFloat = 0
            var tintBlue: CGFloat = 0
            var labelRed: CGFloat = 0
            var labelGreen: CGFloat = 0
            var labelBlue: CGFloat = 0
            XCTAssertTrue(tint.getRed(&tintRed, green: &tintGreen, blue: &tintBlue, alpha: nil))
            XCTAssertTrue(label.getRed(&labelRed, green: &labelGreen, blue: &labelBlue, alpha: nil))
            XCTAssertEqual(tintRed, tintGreen, accuracy: 0.001, "Control tint must be gray in style \(style.rawValue).")
            XCTAssertEqual(tintGreen, tintBlue, accuracy: 0.001, "Control tint must be gray in style \(style.rawValue).")
            XCTAssertEqual(labelRed, labelGreen, accuracy: 0.001, "Action label must be gray in style \(style.rawValue).")
            XCTAssertEqual(labelGreen, labelBlue, accuracy: 0.001, "Action label must be gray in style \(style.rawValue).")
            XCTAssertGreaterThanOrEqual(
                contrastRatio(tint, label),
                4.5,
                "Action controls need readable label contrast in style \(style.rawValue)."
            )
        }
    }

    func testTextSnipFlowCreatesEditsMovesAndDeletes() async throws {
        let library = ModelTestLibrary()
        let model = makeModel(library: library)
        await model.load()

        let createdList = await model.createList(name: "Work")
        XCTAssertTrue(createdList)
        let workID = try XCTUnwrap(model.lists.first(where: { $0.name == "Work" })?.id)
        let createdSnip = await model.createSnip(content: "First draft", in: SnipList.inboxID)
        XCTAssertTrue(createdSnip)
        let snip = try XCTUnwrap(model.selectedSnip)

        let editedSnip = await model.editSnip(snip, content: "Final draft")
        XCTAssertTrue(editedSnip)
        XCTAssertEqual(model.selectedSnip?.content, "Final draft")

        let movedSnip = await model.moveSnip(id: snip.id, to: workID)
        XCTAssertTrue(movedSnip)
        XCTAssertEqual(model.lastSelectedListID, workID)
        XCTAssertEqual(model.selectedSnip?.listID, workID)

        let deletedSnip = await model.deleteSnip(id: snip.id)
        XCTAssertTrue(deletedSnip)
        XCTAssertTrue(model.snips.isEmpty)
        XCTAssertNil(model.selectedSnipID)
        let pruneCalls = await library.pruneCalls()
        XCTAssertGreaterThan(pruneCalls, 0)
    }

    func testQuickComposerCreateDoesNotChangeTheCurrentSelection() async throws {
        let library = ModelTestLibrary()
        let model = makeModel(library: library)
        await model.load()
        let createdList = await model.createList(name: "Work")
        XCTAssertTrue(createdList)
        let workID = try XCTUnwrap(model.lists.first(where: { $0.name == "Work" })?.id)
        model.selectList(SnipList.inboxID)
        model.selectedSnipID = nil

        let created = await model.createSnip(
            content: "Saved in the background",
            in: workID,
            selectCreatedSnip: false
        )

        XCTAssertTrue(created)
        XCTAssertEqual(model.lastSelectedListID, SnipList.inboxID)
        XCTAssertNil(model.selectedSnipID)
        XCTAssertEqual(model.snips.first(where: { $0.content == "Saved in the background" })?.listID, workID)
    }

    func testRecoveryReviewLoadsScopedAttentionRefreshesCurrentAndResolves() async throws {
        let namespace = ICloudSyncNamespaceBinding(
            scope: "private",
            accountLineage: "account-a",
            generation: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "owner-a")]
        )
        let current = Snip(content: "Current", origin: .quickEntry)
        let recoveredValue = Snip(id: UUID(), content: "Recovered", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: recoveredValue.id,
            currentSnipID: current.id,
            recovered: recoveredValue,
            conflictingFields: [.text]
        )
        let library = ModelTestLibrary(
            snips: [current],
            recovery: SnipRecoverySnapshot(pendingSnips: [recovered])
        )
        let recoveryScope = SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)
        XCTAssertNotNil(recoveryScope)
        let model = IOSAppModel(
            library: library,
            recoveryScope: recoveryScope
        )

        await model.load()
        XCTAssertEqual(model.recoverySnapshot.needsAttentionCount, 1)
        XCTAssertEqual(model.recoverySnapshot.pendingSnips, [recovered])
        await library.replaceText("Changed while open", for: current.id)
        await model.load()
        XCTAssertEqual(model.currentSnip(for: recovered)?.content, "Changed while open")

        let resolved = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertTrue(resolved)
        let choices = await library.resolutionChoices()
        XCTAssertEqual(choices, [.keepCurrent])
        XCTAssertEqual(model.recoverySnapshot.needsAttentionCount, 0)
    }

    func testAttachmentInputsUseTheTargetedLibraryCommands() async throws {
        let library = ModelTestLibrary()
        let model = makeModel(library: library)
        await model.load()
        let sourceURL = URL(fileURLWithPath: "/tmp/first-file.txt")
        let replacementURL = URL(fileURLWithPath: "/tmp/replacement-file.txt")

        let created = await model.createSnip(
            content: "",
            in: SnipList.inboxID,
            attachmentURLs: [sourceURL]
        )
        XCTAssertTrue(created)
        let addedURLs = await library.addedAttachmentURLs()
        XCTAssertEqual(addedURLs, [sourceURL])
        let snip = try XCTUnwrap(model.selectedSnip)

        let edited = await model.editSnip(
            snip,
            content: "Now with a file",
            attachmentEdits: [.added(sourceURL: replacementURL)]
        )
        XCTAssertTrue(edited)
        let edit = await library.lastAttachmentEdit
        XCTAssertEqual(edit?.snipID, snip.id)
        XCTAssertEqual(edit?.content, "Now with a file")
        XCTAssertEqual(edit?.edits, [.added(sourceURL: replacementURL)])
    }

    func testCameraPhotoStagesAsAUsableImageAttachment() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnipSnapCameraStagingTests-\(UUID().uuidString)", isDirectory: true)
        defer { AttachmentDraftStager.clean(root) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }

        let staged = try await AttachmentMediaStager.stageCameraImage(image, in: root)
        let values = try staged.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        XCTAssertTrue(values.isRegularFile == true)
        XCTAssertFalse(values.isSymbolicLink == true)
        XCTAssertGreaterThan(staged.byteCount, 0)
        XCTAssertNotNil(UIImage(contentsOfFile: staged.url.path))
        XCTAssertTrue(AttachmentImageType.isImage(fileName: staged.fileName))
    }

    func testCancelledCameraPhotoLeavesNoStagedFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnipSnapCameraCancellationTests-\(UUID().uuidString)", isDirectory: true)
        defer { AttachmentDraftStager.clean(root) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AttachmentMediaStager.stageCameraImage(image, in: root)
        }

        do {
            _ = try await task.value
            XCTFail("A cancelled camera import must not publish a staged file.")
        } catch is CancellationError {
            // The import may have created the shared root before it saw the cancellation.
            let staged = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            XCTAssertEqual(staged, [])
        }
    }

    func testDeleteToastRestoresTheSnipWithoutKeepingSelectionHistory() async throws {
        let library = ModelTestLibrary()
        let model = makeModel(library: library)
        await model.load()
        let didCreate = await model.createSnip(content: "Keep me", in: SnipList.inboxID)
        XCTAssertTrue(didCreate)
        let id = try XCTUnwrap(model.selectedSnipID)

        let didDelete = await model.deleteSnip(id: id)
        XCTAssertTrue(didDelete)
        let toast = try XCTUnwrap(model.toast)
        XCTAssertEqual(toast.message, "Snip deleted")
        XCTAssertEqual(toast.action, .undoDelete)
        XCTAssertFalse(model.snips.contains { $0.id == id })

        await model.performToastActionNow(toast)

        XCTAssertTrue(model.snips.contains { $0.id == id })
        XCTAssertTrue(model.selectedSnipIDs.isEmpty)
        XCTAssertNil(model.toast)
    }

    private func contrastRatio(_ first: UIColor, _ second: UIColor) -> CGFloat {
        let lighter = max(relativeLuminance(first), relativeLuminance(second))
        let darker = min(relativeLuminance(first), relativeLuminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }

    private func relativeLuminance(_ color: UIColor) -> CGFloat {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: nil) else {
            XCTFail("Action colors must resolve to RGB values.")
            return 0
        }
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045
                ? value / 12.92
                : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

@MainActor
final class IOSDoneLimitTests: IOSModelTestCase {
    private func displayDefaults() -> UserDefaults {
        let suite = "done-limit-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func doneSnips(in listID: UUID = SnipList.inboxID) -> [Snip] {
        (1...12).map {
            Snip(createdAt: Date(timeIntervalSince1970: Double($0)), content: "Done \($0)", origin: .agent,
                 listID: listID, isDone: true, manualPosition: Int64($0))
        }
    }

    func testDefaultLimitPreservesNotDoneAndPinnedSnipsAndPersistsUnlimited() async {
        let settings = displayDefaults()
        let done = doneSnips()
        let pending = Snip(content: "Not Done", origin: .quickEntry)
        let pin = Snip(content: "Pinned", origin: .quickEntry, pinnedAt: Date(timeIntervalSince1970: 1))
        let library = ModelTestLibrary(snips: done + [pending, pin])
        let model = IOSAppModel(library: library, defaults: settings)
        await model.load()
        XCTAssertEqual(model.doneLimit, .ten)
        XCTAssertEqual(model.visibleSnips.map(\.id), [pin.id, pending.id] + done[2...].reversed().map(\.id))
        model.setDoneLimit(.unlimited)
        let reopened = IOSAppModel(library: library, defaults: settings)
        await reopened.load()
        XCTAssertEqual(reopened.doneLimit, .unlimited)
        XCTAssertEqual(reopened.visibleSnips.count, 14)
    }

    func testLimitFollowsListOriginAndSortWhileSearchBypassesIt() async {
        let work = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let done = doneSnips()
        let elsewhere = doneSnips(in: work.id)
        let humans = (1...12).map { Snip(content: "Human \($0)", origin: .quickEntry, isDone: true) }
        let model = IOSAppModel(
            library: ModelTestLibrary(snips: done + elsewhere + humans, lists: [.inbox, work]), defaults: displayDefaults()
        )
        await model.load()
        model.originFilter = .agent
        XCTAssertEqual(model.visibleSnips.map(\.id), done[2...].reversed().map(\.id))
        XCTAssertEqual(model.visibleSnips(in: work.id).map(\.id), elsewhere[2...].reversed().map(\.id))
        model.sortMode = .manual
        XCTAssertEqual(model.visibleSnips.map(\.id), Array(done.prefix(10)).map(\.id))
        model.sortMode = .oldestFirst
        XCTAssertEqual(model.visibleSnips.map(\.id), Array(done.prefix(10)).map(\.id))
        model.searchText = "Done"
        XCTAssertEqual(model.visibleSnips.map(\.id), done.map(\.id))
        model.completionFilter = .notDone
        XCTAssertTrue(model.visibleSnips.isEmpty, "iOS keeps its existing completion filter during list search")
        model.completionFilter = .done
        XCTAssertEqual(model.visibleSnips.count, 12)
        model.searchText = " \n "
        XCTAssertEqual(model.visibleSnips.count, 12)
        XCTAssertEqual(model.doneLimit, .ten)
        model.completionFilter = .all
        XCTAssertEqual(model.visibleSnips.count, 10)
        XCTAssertFalse(model.canReorderVisibleSnips)
    }

    func testShrinkingLimitKeepsVisibleSelectionAcrossListsAndAnEditorMounted() async {
        let done = doneSnips()
        let work = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let other = Snip(content: "Elsewhere", origin: .quickEntry, listID: work.id)
        let model = IOSAppModel(
            library: ModelTestLibrary(snips: done + [other], lists: [.inbox, work]), defaults: displayDefaults()
        )
        await model.load()
        model.setDoneLimit(.unlimited)
        model.selectSnips([done[0].id, done[11].id, other.id])
        model.setDoneLimit(.ten)
        XCTAssertEqual(model.selectedSnipIDs, [done[11].id, other.id])
        model.setDoneLimit(.unlimited)
        XCTAssertTrue(model.beginInlineSnipEdit(done[0]))
        let draft = model.snipEditorDraft
        draft?.content += " edited"
        model.setDoneLimit(.ten)
        XCTAssertEqual(model.doneLimit, .unlimited, "An edit with changes holds the limit")
        model.setDoneWindow(.today)
        XCTAssertEqual(model.doneWindow, .anyTime, "An edit with changes holds the age limit")
        model.setDoneSectionCollapsed(true, in: SnipList.inboxID)
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID)?.isCollapsed, false, "An edit with changes holds collapse")
        XCTAssertTrue(model.snipEditorDraft === draft)
        XCTAssertTrue(model.visibleSnips.contains { $0.id == done[0].id })
    }

    func testDoneStatusKeepsEveryMatchingDoneSnipSelectedUntilReturningToAll() async {
        let done = doneSnips()
        let settings = displayDefaults()
        let model = IOSAppModel(library: ModelTestLibrary(snips: done), defaults: settings)
        await model.load()
        model.completionFilter = .done
        XCTAssertEqual(model.visibleSnips.count, 12)
        model.selectSnips([done[0].id, done[11].id])
        model.sortMode = .oldestFirst
        XCTAssertEqual(model.selectedSnipIDs, [done[0].id, done[11].id])
        XCTAssertEqual(SnipDoneLimit.load(from: settings), .ten)
        model.completionFilter = .all
        XCTAssertEqual(model.selectedSnipIDs, [done[0].id])
        XCTAssertEqual(model.visibleSnips.count, 10)
    }

    func testDoneSectionAppliesTheAgeLimitCollapsesAndRevealsPerList() async {
        let settings = displayDefaults()
        let work = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let recent = Snip(content: "Recent", origin: .agent, isDone: true, doneAt: Date())
        let old = Snip(content: "Old", origin: .agent, isDone: true, doneAt: Date(timeIntervalSinceNow: -40 * 86_400))
        let pending = Snip(content: "Open", origin: .agent)
        let elsewhere = Snip(content: "Elsewhere", origin: .agent, listID: work.id, isDone: true, doneAt: Date())
        let library = ModelTestLibrary(snips: [recent, old, pending, elsewhere], lists: [.inbox, work])
        let model = IOSAppModel(library: library, defaults: settings)
        await model.load()
        XCTAssertEqual(model.doneWindow, .anyTime)
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID), SnipDoneSection(doneCount: 2, hiddenCount: 0, isCollapsed: false))

        model.setDoneWindow(.pastMonth)
        XCTAssertEqual(Set(model.visibleSnips.map(\.id)), [recent.id, pending.id])
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID)?.hiddenCount, 1)
        model.revealHiddenDone(in: SnipList.inboxID)
        XCTAssertEqual(Set(model.visibleSnips.map(\.id)), [recent.id, old.id, pending.id])

        model.selectSnips([recent.id, pending.id])
        model.setDoneSectionCollapsed(true, in: SnipList.inboxID)
        XCTAssertEqual(model.visibleSnips.map(\.id), [pending.id])
        XCTAssertEqual(model.selectedSnipIDs, [pending.id])
        XCTAssertEqual(model.visibleSnips(in: work.id).map(\.id), [elsewhere.id], "Collapse belongs to one list")

        let reopened = IOSAppModel(library: library, defaults: settings)
        await reopened.load()
        XCTAssertEqual(reopened.doneWindow, .pastMonth)
        XCTAssertEqual(reopened.doneSection(in: SnipList.inboxID)?.isCollapsed, true)
        reopened.setDoneSectionCollapsed(false, in: SnipList.inboxID)
        XCTAssertEqual(Set(reopened.visibleSnips.map(\.id)), [recent.id, pending.id])
    }

    func testDoneSectionDoesNotCountTheEditedSnipAsHidden() async {
        let recent = Snip(content: "Recent", origin: .agent, isDone: true, doneAt: Date())
        let old = Snip(content: "Old", origin: .agent, isDone: true, doneAt: Date(timeIntervalSinceNow: -40 * 86_400))
        let model = IOSAppModel(library: ModelTestLibrary(snips: [recent, old]), defaults: displayDefaults())
        await model.load()
        model.setDoneWindow(.pastMonth)
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID)?.hiddenCount, 1)
        XCTAssertFalse(model.canReorderVisibleDoneSnips)

        XCTAssertTrue(model.beginInlineSnipEditFromSearch(old))
        XCTAssertEqual(Set(model.visibleSnips.map(\.id)), [recent.id, old.id])
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID), SnipDoneSection(doneCount: 2, hiddenCount: 0, isCollapsed: false))
        XCTAssertTrue(model.canReorderVisibleDoneSnips)

        model.cancelInlineSnipEdit()
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID)?.hiddenCount, 1)

        let done = doneSnips()
        let limited = IOSAppModel(library: ModelTestLibrary(snips: done), defaults: displayDefaults())
        await limited.load()
        XCTAssertTrue(limited.beginInlineSnipEdit(done[0]))
        XCTAssertEqual(limited.doneSection(in: SnipList.inboxID)?.hiddenCount, 1, "Only the edited snip leaves the count")
    }

    func testOpenSnipsReorderWhileTheDoneSectionHidesDoneSnips() async {
        let old = Snip(createdAt: Date(timeIntervalSince1970: 1), content: "Old", origin: .agent,
                       isDone: true, doneAt: Date(timeIntervalSinceNow: -40 * 86_400))
        let recent = Snip(createdAt: Date(timeIntervalSince1970: 2), content: "Recent", origin: .agent,
                          isDone: true, doneAt: Date())
        let first = Snip(createdAt: Date(timeIntervalSince1970: 3), content: "First", origin: .agent)
        let second = Snip(createdAt: Date(timeIntervalSince1970: 4), content: "Second", origin: .agent)
        let model = IOSAppModel(
            library: ModelTestLibrary(snips: [old, recent, first, second]), defaults: displayDefaults()
        )
        await model.load()
        model.setDoneWindow(.pastMonth)
        XCTAssertEqual(model.visibleSnips.map(\.id), [second.id, first.id, recent.id])
        XCTAssertTrue(model.canReorderVisibleSnips)
        XCTAssertFalse(model.canReorderVisibleDoneSnips)
        let moved = await model.placeVisibleSnips([first.id, second.id, recent.id])
        XCTAssertTrue(moved)
        model.setDoneWindow(.anyTime)
        XCTAssertEqual(model.visibleSnips.map(\.id), [first.id, second.id, recent.id, old.id],
                       "Hidden Done snips keep their order")
        model.setDoneSectionCollapsed(true, in: SnipList.inboxID)
        XCTAssertTrue(model.canReorderVisibleSnips)
        XCTAssertFalse(model.canReorderVisibleDoneSnips)
        let movedBack = await model.placeVisibleSnips([second.id, first.id])
        XCTAssertTrue(movedBack)
        model.setDoneSectionCollapsed(false, in: SnipList.inboxID)
        XCTAssertEqual(model.visibleSnips.map(\.id), [second.id, first.id, recent.id, old.id])
        XCTAssertLessThan(
            model.snips.first { $0.id == first.id }!.manualSortKey, model.snips.first { $0.id == recent.id }!.manualSortKey,
            "Collapsed Done snips stay after the open ones in manual order"
        )

        // An unchanged edit shows a collapsed Done snip; a drag closes the edit and that row with it.
        XCTAssertTrue(model.beginInlineSnipEdit(old))
        model.setDoneSectionCollapsed(true, in: SnipList.inboxID)
        XCTAssertNil(model.snipEditorDraft, "Collapsing closes an unchanged edit")
        XCTAssertTrue(model.beginInlineSnipEdit(old))
        XCTAssertEqual(model.visibleSnips.map(\.id), [second.id, first.id, old.id])
        let movedWhileEditing = await model.placeVisibleSnips([first.id, second.id, old.id])
        XCTAssertTrue(movedWhileEditing)
        XCTAssertNil(model.snipEditorDraft)
        XCTAssertEqual(model.visibleSnips.map(\.id), [first.id, second.id])
    }

    func testSortChangeRemovesOnlySelectionHiddenByTheDoneLimit() async {
        let done = doneSnips()
        let human = Snip(content: "Gathered human", origin: .quickEntry)
        let model = IOSAppModel(library: ModelTestLibrary(snips: done + [human]), defaults: displayDefaults())
        await model.load()
        model.selectSnips([done[11].id, done[5].id, human.id])
        model.originFilter = .agent
        model.sortMode = .manual
        XCTAssertEqual(model.selectedSnipIDs, [done[5].id, human.id])
        model.setDoneLimit(.unlimited)
        XCTAssertEqual(model.selectedSnipIDs, [done[5].id, human.id])
    }

    func testDoneMutationAndReloadDropSelectionThatFallsPastTheLimit() async {
        let done = doneSnips()
        let pending = Snip(createdAt: Date(timeIntervalSince1970: 100), content: "Next Done", origin: .agent)
        let library = ModelTestLibrary(snips: done + [pending])
        let model = IOSAppModel(library: library, defaults: displayDefaults())
        await model.load()
        model.selectSnips([done[2].id, done[11].id])
        let changed = await model.toggleDone(id: pending.id)
        XCTAssertTrue(changed)
        XCTAssertEqual(model.selectedSnipIDs, [done[11].id])
        await model.load()
        XCTAssertEqual(model.selectedSnipIDs, [done[11].id])
    }
    func testLiveDoneChangeKeepsEditorMountedUntilCancellation() async {
        let done = doneSnips()
        let pending = Snip(createdAt: Date(timeIntervalSince1970: 100), content: "Next Done", origin: .agent)
        let model = IOSAppModel(library: ModelTestLibrary(snips: done + [pending]), defaults: displayDefaults())
        await model.load()
        XCTAssertTrue(model.beginInlineSnipEdit(done[2]))
        let draft = model.snipEditorDraft
        let changed = await model.toggleDone(id: pending.id)
        XCTAssertTrue(changed)
        XCTAssertTrue(model.snipEditorDraft === draft)
        XCTAssertTrue(model.visibleSnips.contains { $0.id == done[2].id })
        model.cancelInlineSnipEdit()
        XCTAssertFalse(model.visibleSnips.contains { $0.id == done[2].id })
        XCTAssertNil(model.selectedSnipID)
    }

    func testClearingSearchReappliesLimitToGatheredAndSingleSelection() async {
        let done = doneSnips()
        let model = IOSAppModel(library: ModelTestLibrary(snips: done), defaults: displayDefaults())
        await model.load()
        model.searchText = "Done"
        model.selectSnips([done[0].id, done[11].id])
        model.selectedSnipID = done[0].id
        model.searchText = ""
        XCTAssertEqual(model.selectedSnipIDs, [done[11].id])
        XCTAssertNil(model.selectedSnipID)
    }

}
