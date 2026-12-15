import Foundation
import SnipSnapCore
import SnipSnapPersistence
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS

@MainActor
final class ShareExtensionDiagnosticsTests: XCTestCase {
    func testIntakeCopyFailureRecordsSafeLoadFailure() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = DiagnosticExtensionContext()
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) { completion in
            completion(URL(fileURLWithPath: "/nonexistent/private-snippet.png"), false, nil)
            return nil
        }
        let item = NSExtensionItem()
        item.attachments = [provider]
        context.items = [item]
        let events = ExtensionDiagnosticEvents()
        let model = ShareExtensionModel(extensionContext: context, sharedRootURL: root, diagnostics: events.recorder)
        await model.load()
        XCTAssertEqual(events.values.map(\.operation), ["share.extension_load"])
        XCTAssertEqual(events.values.first?.outcome, .failed)
        XCTAssertFalse(events.values.first!.line.contains("private-snippet"))
        guard case .failed = model.phase else { return XCTFail("Expected the visible intake failure") }
    }

    func testSaveFailureRecordsSafePublicationFailure() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let events = ExtensionDiagnosticEvents()
        let model = ShareExtensionModel(extensionContext: DiagnosticExtensionContext(), sharedRootURL: root,
            diagnostics: events.recorder, saveImport: { _ in throw CocoaError(.fileWriteNoPermission) })
        await model.load()
        model.content = "private snip"
        await model.save()
        XCTAssertEqual(events.values.map(\.operation), ["share.extension_save"])
        XCTAssertEqual(events.values.first?.errorCode, "cocoa.513")
    }

    func testStagingInitializationFailureDiffersFromUnavailableGroup() async throws {
        let events = ExtensionDiagnosticEvents()
        let model = ShareExtensionModel(extensionContext: DiagnosticExtensionContext(), sharedRootURL: temporaryRoot(),
            diagnostics: events.recorder, makeStaging: { _ in throw CocoaError(.fileWriteNoPermission) })
        await model.load()
        guard case .failed = model.phase else { return XCTFail("Expected staging failure") }
        XCTAssertEqual(events.values.map(\.operation), ["share.extension_startup"])
        XCTAssertEqual(events.values.first?.errorCode, "cocoa.513")
        let missing = ExtensionDiagnosticEvents()
        let unavailable = ShareExtensionModel(extensionContext: DiagnosticExtensionContext(), sharedRootURL: nil, diagnostics: missing.recorder)
        await unavailable.load()
        XCTAssertEqual(unavailable.phase, .unavailable)
        XCTAssertEqual(missing.values.first?.errorCode, "share.sharedContainerUnavailable")
    }

    func testExpectedCancellationIsQuietButUnrelatedDomainCodeIsFailure() async throws {
        let errors: [any Error] = [CancellationError(), CocoaError(.userCancelled), URLError(.cancelled),
            NSError(domain: "private.domain", code: NSUserCancelledError)]
        for error in errors {
            let root = temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let events = ExtensionDiagnosticEvents()
            let model = ShareExtensionModel(extensionContext: DiagnosticExtensionContext(), sharedRootURL: root,
                diagnostics: events.recorder, saveImport: { _ in throw error })
            await model.load()
            model.content = "private snip"
            await model.save()
            let unrelated = (error as NSError).domain == "private.domain"
            XCTAssertEqual(events.values.count, unrelated ? 1 : 0)
            XCTAssertEqual(model.canSave, !unrelated)
        }
    }

    func testProviderCancellationIsQuietAndUnrelatedDomainIsReported() async throws {
        let errors: [any Error] = [CocoaError(.userCancelled), URLError(.cancelled),
            NSError(domain: "private.domain", code: URLError.cancelled.rawValue)]
        for error in errors {
            let root = temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let context = DiagnosticExtensionContext()
            let provider = NSItemProvider()
            provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) { completion in
                completion(nil, false, error)
                return nil
            }
            let item = NSExtensionItem()
            item.attachments = [provider]
            context.items = [item]
            let events = ExtensionDiagnosticEvents()
            let model = ShareExtensionModel(extensionContext: context, sharedRootURL: root, diagnostics: events.recorder)
            await model.load()
            let unrelated = (error as NSError).domain == "private.domain"
            XCTAssertEqual(events.values.count, unrelated ? 1 : 0)
            if unrelated {
                XCTAssertNil(context.cancellation)
                guard case .failed = model.phase else { return XCTFail("Real provider failure stays visible") }
            } else {
                _ = await TestReadiness.wait { context.cancellation != nil }
                XCTAssertNotEqual(model.phase, .loading, "Cancellation must settle the loading screen")
                XCTAssertEqual(context.cancellation?.domain, NSCocoaErrorDomain)
                XCTAssertEqual(context.cancellation?.code, NSUserCancelledError)
                XCTAssertFalse(context.completed)
                XCTAssertFalse(model.canSave)
            }
        }
    }

    func testCancelledLoadTaskIsQuiet() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = DiagnosticExtensionContext()
        let item = NSExtensionItem()
        item.attributedContentText = NSAttributedString(string: "private text")
        context.items = [item]
        let events = ExtensionDiagnosticEvents()
        let model = ShareExtensionModel(extensionContext: context, sharedRootURL: root, diagnostics: events.recorder)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await model.load()
        }
        await task.value
        XCTAssertTrue(events.values.isEmpty)
        XCTAssertEqual(model.phase, .loading, "A cancelled load must not open the editor")
        XCTAssertEqual(model.content, "")
        XCTAssertFalse(model.canSave)
    }

    func testHealthyLoadAndSaveStayQuietPublishAndComplete() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = DiagnosticExtensionContext()
        let events = ExtensionDiagnosticEvents()
        let model = ShareExtensionModel(extensionContext: context, sharedRootURL: root,
            defaults: scopedDefaults(), diagnostics: events.recorder)
        await model.load()
        model.content = "private snip"
        await model.save()
        XCTAssertEqual(model.phase, .published)
        XCTAssertTrue(context.completed)
        XCTAssertTrue(events.values.isEmpty)
        let pending = await ShareImportStore(sharedRootURL: root).pendingImportCount()
        XCTAssertEqual(pending, 1, "A published share must be durable in the pending-import inbox")
    }

    func testShareUsesSelectedLibraryAndRemembersEachDestinationIndependently() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = scopedDefaults()
        let routing = ShareAccountRouting(sharedRootURL: root)
        let account = UUID()
        let work = SnipList(id: UUID(), name: "Work", systemImage: "list.bullet", position: 1)
        // Even a list ID that exists in both libraries must not carry over.
        try await routing.imports(for: nil).publishAvailableLists([.inbox, work])
        try routing.select(account)
        try await routing.imports(for: account).publishAvailableLists([.inbox, work])
        let context = DiagnosticExtensionContext()
        let share = ShareExtensionModel(extensionContext: context, sharedRootURL: root, defaults: defaults)
        await share.load()
        XCTAssertEqual(share.lists, [.inbox, work])
        share.destinationListID = work.id
        share.content = "Shared into Work"
        await share.save()
        XCTAssertTrue(context.completed)
        let pending = await routing.imports(for: account).pendingImportCount()
        XCTAssertEqual(pending, 1)

        try routing.select(nil)
        let device = ShareExtensionModel(extensionContext: DiagnosticExtensionContext(),
            sharedRootURL: root, defaults: defaults)
        await device.load()
        XCTAssertEqual(device.destinationListID, SnipList.inboxID)
        let devicePending = await routing.imports(for: nil).pendingImportCount()
        XCTAssertEqual(devicePending, 0)
        try routing.select(account)
        let reopened = ShareExtensionModel(extensionContext: DiagnosticExtensionContext(),
            sharedRootURL: root, defaults: defaults)
        await reopened.load()
        XCTAssertEqual(reopened.destinationListID, work.id)
    }

    func testSwitchAfterShareOpensBlocksSaveAndKeepsBothQueuesEmpty() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let routing = ShareAccountRouting(sharedRootURL: root)
        let account = UUID()
        try routing.select(account)
        let context = DiagnosticExtensionContext()
        let events = ExtensionDiagnosticEvents()
        let share = ShareExtensionModel(extensionContext: context, sharedRootURL: root,
            defaults: scopedDefaults(), diagnostics: events.recorder)
        try routing.select(nil)
        await share.load()
        share.content = "Keep this private"
        await share.save()
        XCTAssertEqual(share.phase, .failed(ShareImportError.unavailableAccount.localizedDescription))
        XCTAssertFalse(context.completed)
        XCTAssertEqual(events.values.map(\.operation), ["share.extension_save"])
        for id in [account, nil] {
            let count = await routing.imports(for: id).pendingImportCount()
            XCTAssertEqual(count, 0)
        }
    }

    func testCorruptSelectionBlocksExtensionBeforeProviderIntake() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try ShareAccountRouting(sharedRootURL: root).select(UUID())
        try Data("{}".utf8).write(to: root.appendingPathComponent("ShareAccounts/selected.json"))
        let events = ExtensionDiagnosticEvents()
        let share = ShareExtensionModel(extensionContext: DiagnosticExtensionContext(), sharedRootURL: root,
            diagnostics: events.recorder, makeStaging: { url in
                XCTFail("Never stage a share until its destination is known")
                return try ShareImportStagingArea(sharedRootURL: url)
            })
        await share.load()
        XCTAssertEqual(share.phase, .failed(ShareImportError.unavailableAccount.localizedDescription))
        XCTAssertEqual(events.values.map(\.operation), ["share.extension_startup"])
    }

    func testSaveFailureWhoseTaskIsCancelledReturnsToEditing() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = DiagnosticExtensionContext()
        let cancelsSaveTask = AppDiagnosticRecorder { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let model = ShareExtensionModel(extensionContext: context, sharedRootURL: root,
            diagnostics: cancelsSaveTask, saveImport: { _ in throw CocoaError(.fileWriteNoPermission) })
        await model.load()
        model.content = "private snip"
        await Task { await model.save() }.value
        XCTAssertEqual(model.phase, .editing)
        XCTAssertFalse(context.completed)
    }

    func testSaveTaskCancelledAfterDurableSaveStaysPublishedWithoutCompleting() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = DiagnosticExtensionContext()
        let model = ShareExtensionModel(extensionContext: context, sharedRootURL: root,
            diagnostics: ExtensionDiagnosticEvents().recorder,
            saveImport: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        await model.load()
        model.content = "private snip"
        await Task { await model.save() }.value
        XCTAssertEqual(model.phase, .published)
        XCTAssertFalse(context.completed)
    }

    func testUserCancelAfterCancelledDurableSaveCancelsRequest() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = DiagnosticExtensionContext()
        let model = ShareExtensionModel(extensionContext: context, sharedRootURL: root,
            diagnostics: ExtensionDiagnosticEvents().recorder,
            saveImport: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        await model.load()
        model.content = "private snip"
        await Task { await model.save() }.value
        XCTAssertEqual(model.phase, .published)
        XCTAssertFalse(context.completed)
        model.cancel()
        _ = await TestReadiness.wait { context.cancellation != nil }
        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertFalse(context.completed)
        XCTAssertEqual(context.cancellation?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(context.cancellation?.code, NSUserCancelledError)
    }

    func testUserCancelDuringSaveCancelsRequest() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = DiagnosticExtensionContext()
        var model: ShareExtensionModel?
        model = ShareExtensionModel(extensionContext: context, sharedRootURL: root,
            diagnostics: ExtensionDiagnosticEvents().recorder, saveImport: { _ in model?.cancel() })
        let share = try XCTUnwrap(model)
        await share.load()
        share.content = "private snip"
        await share.save()
        _ = await TestReadiness.wait { context.cancellation != nil }
        XCTAssertEqual(share.phase, .cancelled)
        XCTAssertFalse(context.completed)
        XCTAssertEqual(context.cancellation?.code, NSUserCancelledError)
    }

    private func scopedDefaults() -> UserDefaults {
        let suite = "share-extension-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
}

private final class ExtensionDiagnosticEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AppDiagnosticEvent] = []
    var values: [AppDiagnosticEvent] { lock.withLock { events } }
    var recorder: AppDiagnosticRecorder { AppDiagnosticRecorder { [self] event in lock.withLock { events.append(event) } } }
}

private final class DiagnosticExtensionContext: NSExtensionContext {
    var items: [NSExtensionItem] = []
    var completed = false
    var cancellation: NSError?
    override var inputItems: [Any] { items }
    override func cancelRequest(withError error: any Error) {
        cancellation = error as NSError
    }
    override func completeRequest(returningItems items: [Any]?, completionHandler: (@Sendable (Bool) -> Void)? = nil) {
        completed = true
        completionHandler?(true)
    }
}
