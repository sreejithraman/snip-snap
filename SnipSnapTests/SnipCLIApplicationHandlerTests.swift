import AppKit
import Foundation
import SnipSnapCore
import SwiftUI
import XCTest
@testable import SnipSnap
import SnipSnapPersistence

final class SnipCLIApplicationHandlerTests: StoreBackedTestCase {
    @MainActor
    func testAdditionalLibraryStatusDoesNotAuthorizeDeviceClipboardSyncOrModeChanges() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []), defaults: defaults(),
            clipboardHistory: ClipboardHistory(pasteboard: pasteboard, defaults: defaults(), storeURL: try storeURL()),
            additionalAccountID: UUID()
        )
        let deviceSettings = SyncedContentSettingsModel(mode: .localOnly)
        let handler = makeHandler(
            model: model, syncSettings: SyncedContentSettingsModel(mode: .iCloudSync),
            clipboardSyncSettings: deviceSettings
        )
        let library = try await handle(.syncStatus, using: handler, model: model)
        let clipboard = try await handle(.clipboardSyncStatus, using: handler, model: model)
        guard case .application(let sync) = library.extendedResult,
              case .application(let history) = clipboard.extendedResult else {
            return XCTFail("Expected library and clipboard statuses")
        }
        XCTAssertEqual(sync.values["mode"], "icloud-sync")
        XCTAssertEqual(history.values["can-enable"], "false")
        do {
            _ = try await handle(
                .setSync(enabled: true, useCurrentCache: false, expectedRevision: sync.revision),
                using: handler, model: model
            )
            XCTFail("Additional accounts must be managed in Settings")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Manage additional accounts in iCloud settings.")
        }
        XCTAssertEqual(deviceSettings.mode, .localOnly)
    }

    @MainActor
    func testOriginSettingsSnapshotRevisionCompatibilityAndEditingGuard() async throws {
        let snip = Snip(content: "Manual draft", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        let handler = makeHandler(model: model)
        func settings() async throws -> SnipCLIApplicationResult {
            let receipt = try await handle(.settingsShow, using: handler, model: model)
            guard case .application(let result) = receipt.extendedResult else {
                throw SnipLibraryError.invalidCommand
            }
            return result
        }
        let initial = try await settings()
        XCTAssertEqual(initial.values["origin-filter"], "all")
        _ = try await handle(.setSetting(key: .originFilter, value: "human", expectedRevision: initial.revision),
                             using: handler, model: model)
        let human = try await settings()
        XCTAssertEqual(human.values["origin-filter"], "human")
        XCTAssertEqual(human.values["agent-snips-only"], "off")
        XCTAssertNotEqual(human.revision, initial.revision)
        do {
            _ = try await handle(.setSetting(key: .originFilter, value: "agent", expectedRevision: initial.revision),
                                 using: handler, model: model)
            XCTFail("The previous filter revision must be stale.")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                "The state changed. Read its status again and use the latest revision with a new request ID."
            )
        }
        XCTAssertEqual(model.originFilter, .human)
        _ = try await handle(.setSetting(key: .agentSnipsOnly, value: "on", expectedRevision: human.revision),
                             using: handler, model: model)
        let agent = try await settings()
        XCTAssertEqual(agent.values["origin-filter"], "agent")
        XCTAssertEqual(agent.values["agent-snips-only"], "on")
        _ = try await handle(.setSetting(key: .agentSnipsOnly, value: "off", expectedRevision: agent.revision),
                             using: handler, model: model)
        let all = try await settings()
        XCTAssertEqual(all.values["origin-filter"], "all")
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)
        for key in [SnipCLIApplicationSetting.originFilter, .agentSnipsOnly] {
            do {
                _ = try await handle(.setSetting(key: key, value: key == .originFilter ? "human" : "on",
                                                expectedRevision: all.revision), using: handler, model: model)
                XCTFail("Changing origin must preserve the inline editor.")
            } catch SnipCLIRequestError.editingInProgress {}
        }
        XCTAssertEqual(model.originFilter, .all)
    }

    @MainActor
    func testICloudRetryRejectsAnEditorWithoutReplacingItsLibrary() async throws {
        let snip = Snip(content: "Draft being edited", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertTrue(beganEditing)
        let originalScope = model.cliScopeToken
        let cloud = ApplicationCLICloudEffects {
            await model.replaceLibrary(InMemorySnipLibrary(snips: []),
                                       recoveryScope: SnipRecoveryScope("replacement"))
        }
        let handler = makeHandler(model: model, cloud: cloud)

        do {
            _ = try await handle(.retrySync, using: handler, model: model)
            XCTFail("Retry must preserve the open editor, including when iCloud sync is already enabled.")
        } catch SnipCLIRequestError.editingInProgress {}

        XCTAssertEqual(model.editingID, snip.id)
        XCTAssertEqual(model.cliScopeToken, originalScope)
        XCTAssertEqual(model.filteredSnips.map(\.content), ["Draft being edited"])
    }

    @MainActor
    func testRetryReservesEditingUntilReplacementAndReturnsTheResultingScope() async throws {
        let snip = Snip(content: "Original", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        let gate = ApplicationCLITransitionGate()
        let replacement = Snip(content: "Downloaded collection", origin: .quickEntry)
        let cloud = ApplicationCLICloudEffects {
            await gate.suspend()
            await model.replaceLibrary(InMemorySnipLibrary(snips: [replacement]),
                                       recoveryScope: SnipRecoveryScope("downloaded"))
        }
        let handler = makeHandler(model: model, cloud: cloud)
        let request = SnipCLIRequest(action: .extended(.application(.retrySync)), scopeToken: model.cliScopeToken)
        let retry = Task { try await handler.handle(request, action: .retrySync) }
        await gate.waitUntilEntered()

        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertFalse(beganEditing)
        XCTAssertNil(model.editingID)
        do {
            _ = try await handle(.search(query: "Must wait"), using: handler, model: model)
            XCTFail("Search must wait for the reserved scope transition.")
        } catch SnipLibraryError.modeTransitionInProgress {}
        XCTAssertEqual(model.query, "")
        gate.resume()
        let receipt = try await retry.value

        XCTAssertEqual(receipt.status, .success)
        XCTAssertEqual(receipt.scopeToken, request.scopeToken)
        XCTAssertNotEqual(receipt.resultingScopeToken, request.scopeToken)
        XCTAssertEqual(receipt.resultingScopeToken, model.cliScopeToken)
        XCTAssertEqual(model.filteredSnips.map(\.content), ["Downloaded collection"])
        let beganEditingAfterRetry = await model.beginEditing(replacement.id)
        XCTAssertTrue(beganEditingAfterRetry, "The reservation must end after replacement finishes.")
    }

    @MainActor
    func testFailedRetryReportsFailure() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        await model.waitForInitialLoad()
        let settings = SyncedContentSettingsModel(mode: .iCloudSync)
        let cloud = ApplicationCLICloudEffects {
            await settings.performExplicitSync { settings.recordSyncFailure(.waitingForConnection) }
        }
        let handler = makeHandler(model: model, cloud: cloud, syncSettings: settings)

        let receipt = try await handle(.retrySync, using: handler, model: model)

        XCTAssertEqual(receipt.status, .failed)
        XCTAssertEqual(receipt.message, settings.detail)
    }

    @MainActor
    func testRetryWhileSyncTurnsOffStillRefuses() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        await model.waitForInitialLoad()
        let retries = ApplicationCLIRetryCounter()
        let settings = SyncedContentSettingsModel(mode: .iCloudSync, initialState: .disabling)
        let handler = makeHandler(
            model: model, cloud: ApplicationCLICloudEffects { retries.record() }, syncSettings: settings
        )

        do {
            _ = try await handle(.retrySync, using: handler, model: model)
            XCTFail("Turning sync off must report its own outcome.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "iCloud sync is busy or unavailable. Check sync status.")
        }

        XCTAssertEqual(retries.count, 0)
    }

    @MainActor
    func testHideLeavesADialogOpen() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true }, accessibilitySetupDefaults: defaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderFront(nil)
        defer { coordinator.hidePanel(restoringPreviousApplication: false) }
        var dismissed = false
        coordinator.presentPanelDialog(id: .deleteClipboardEntry(UUID()), title: "Dialog", onDismiss: {
            dismissed = true
        }) { Text("Dialog") }
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        let handler = makeHandler(model: model, coordinator: coordinator, panel: panel)

        do {
            _ = try await handle(.hide, using: handler, model: model)
            XCTFail("A CLI hide must leave the dialog open.")
        } catch SnipCLIRequestError.editingInProgress {}

        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(dismissed)
    }

    @MainActor
    func testHideAndSettingsLeaveAnOpenListEditorAndItsDraft() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        await model.waitForInitialLoad()
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true }, accessibilitySetupDefaults: defaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderFront(nil)
        defer { coordinator.hidePanel(restoringPreviousApplication: false) }
        let handler = makeHandler(model: model, coordinator: coordinator, panel: panel)
        let status = try await handle(.settingsShow, using: handler, model: model)
        guard case .application(let settings) = status.extendedResult else {
            return XCTFail("Expected settings status.")
        }
        let work = SnipList(id: UUID(), name: "Work", systemImage: "briefcase", position: 1)
        coordinator.presentRailList(.edit(work))
        let session = try XCTUnwrap(coordinator.panelDialogs.railList)
        session.draft.name = "Unsaved list name"

        let actions: [SnipCLIApplicationAction] = [
            .hide, .setSetting(key: .appearance, value: "dark", expectedRevision: settings.revision)
        ]
        for action in actions {
            do {
                _ = try await handle(action, using: handler, model: model)
                XCTFail("The open list editor must keep its draft: \(action)")
            } catch SnipCLIRequestError.editingInProgress {}
            XCTAssertTrue(coordinator.panelDialogs.railList === session)
            XCTAssertEqual(session.draft.name, "Unsaved list name")
            XCTAssertTrue(panel.isVisible)
            XCTAssertEqual(model.appearance, .system)
        }
    }

    @MainActor
    func testFailedEnableReleasesTheReservationSoEditingCanResume() async throws {
        let snip = Snip(content: "Local draft", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        let gate = ApplicationCLITransitionGate()
        let settings = SyncedContentSettingsModel(mode: .localOnly, enableAction: {
            await gate.suspend()
            throw SnipLibraryError.storeUnavailable
        })
        let handler = makeHandler(model: model, syncSettings: settings)
        let status = try await handle(.syncStatus, using: handler, model: model)
        guard case .application(let result) = status.extendedResult else {
            return XCTFail("Expected application status.")
        }
        let action = SnipCLIApplicationAction.setSync(
            enabled: true, useCurrentCache: false, expectedRevision: result.revision
        )
        let request = SnipCLIRequest(action: .extended(.application(action)), scopeToken: model.cliScopeToken)
        let enable = Task { try await handler.handle(request, action: action) }
        await gate.waitUntilEntered()

        let beganDuringEnable = await model.beginEditing(snip.id)
        XCTAssertFalse(beganDuringEnable)
        gate.resume()
        let receipt = try await enable.value

        XCTAssertEqual(receipt.status, .failed)
        XCTAssertEqual(receipt.resultingScopeToken, request.scopeToken)
        let beganAfterFailure = await model.beginEditing(snip.id)
        XCTAssertTrue(beganAfterFailure)
    }

    @MainActor
    func testStatusFindsASwitchWhoseReadinessCheckFailedOnceItsLibraryIsShown() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        await model.waitForInitialLoad()
        let origin = model.cliScopeToken
        let store = SnipCLIRequestStore(rootURL: try storeURL().deletingLastPathComponent())
        let cloud = ApplicationCLIActiveStore(model: model)
        let lifecycle = SnipCLIAppLifecycle(store: store, instance: SnipCLIAppInstance(
            pid: getpid(), launchDate: Date(), applicationURL: URL(fileURLWithPath: "/Applications/Snip Snap.app")))
        try await lifecycle.start(reconcile: { try await cloud.reconcile() }, scheduleSync: {}).value
        // The switch commits to the destination library, which the app then fails to open.
        let settings = SyncedContentSettingsModel(mode: .localOnly, enableAction: {
            await cloud.commit(SnipRecoveryScope("destination"))
            return .enabled
        })
        settings.setEnableCompletionAction { try await lifecycle.refresh() }
        let handler = makeHandler(model: model, syncSettings: settings, activeScopeToken: {
            AppModel.cliScopeToken(for: cloud.activeScope)
        })
        let status = try await handle(.syncStatus, using: handler, model: model)
        guard case .application(let result) = status.extendedResult else {
            return XCTFail("Expected application status.")
        }
        let action = SnipCLIApplicationAction.setSync(
            enabled: true, useCurrentCache: false, expectedRevision: result.revision
        )
        let request = SnipCLIRequest(action: .extended(.application(action)), scopeToken: origin)
        _ = try await store.enqueue(request)
        cloud.opensLibrary = false

        await store.processPending { request in try await handler.handle(request, action: action) }

        XCTAssertEqual(model.cliScopeToken, origin)
        let suspended = try await store.activeScopeToken()
        XCTAssertNil(suspended)
        cloud.opensLibrary = true
        try await lifecycle.refresh()
        XCTAssertNotEqual(model.cliScopeToken, origin)
        guard case .completed(let receipt) = try await store.state(for: request.requestID) else {
            return XCTFail("Status must find the switch in the library its result lives in.")
        }
        XCTAssertTrue(receipt.matches(request))
        XCTAssertEqual(receipt.resultingScopeToken, model.cliScopeToken)
    }

    @MainActor
    func testEnablingSyncThatIsAlreadyOnAnswersWithoutReadingTheActiveLibrary() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        await model.waitForInitialLoad()
        let handler = makeHandler(model: model, activeScopeToken: {
            XCTFail("Nothing switched, so the active library must not be read.")
            throw SnipLibraryError.storeUnavailable
        })
        let status = try await handle(.syncStatus, using: handler, model: model)
        guard case .application(let result) = status.extendedResult else {
            return XCTFail("Expected application status.")
        }

        let receipt = try await handle(.setSync(enabled: true, useCurrentCache: false,
                                                expectedRevision: result.revision),
                                       using: handler, model: model)

        XCTAssertEqual(receipt.status, .success)
        XCTAssertEqual(receipt.resultingScopeToken, receipt.scopeToken)
    }

    @MainActor
    func testSwitchWhoseLibraryCannotBeReadLeavesItsOutcomeUnknown() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        await model.waitForInitialLoad()
        let settings = SyncedContentSettingsModel(mode: .localOnly, enableAction: { .enabled })
        let handler = makeHandler(model: model, syncSettings: settings,
                                  activeScopeToken: { throw SnipLibraryError.storeUnavailable })

        do {
            _ = try await handle(.retrySync, using: handler, model: model)
            XCTFail("A switch must not report a library it could not read.")
        } catch is SnipCLIOutcomeUncertain {}

        XCTAssertEqual(settings.mode, .iCloudSync)
    }

    @MainActor
    func testSettingsChangeRejectsAPendingForm() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true }, accessibilitySetupDefaults: defaults()
        )
        coordinator.presentPanelDialog(id: .deleteClipboardEntry(UUID()), title: "Dialog", onDismiss: {}) {
            Text("Pending form")
        }
        defer { coordinator.hidePanel(restoringPreviousApplication: false) }
        XCTAssertTrue(model.cliDialogIsPresented())
        let handler = makeHandler(model: model, coordinator: coordinator)
        let status = try await handle(.settingsShow, using: handler, model: model)
        guard case .application(let result) = status.extendedResult else {
            return XCTFail("Expected settings status.")
        }

        do {
            _ = try await handle(.setSetting(key: .appearance, value: "dark", expectedRevision: result.revision),
                                 using: handler, model: model)
            XCTFail("A queued form must retain ownership until it closes.")
        } catch SnipCLIRequestError.editingInProgress {}

        XCTAssertEqual(model.appearance, .system)
        XCTAssertTrue(model.cliDialogIsPresented())
    }

    @MainActor
    private func makeHandler(
        model: AppModel,
        cloud: (any LibrarySyncing)? = nil,
        syncSettings: SyncedContentSettingsModel? = nil,
        clipboardSyncSettings: SyncedContentSettingsModel? = nil,
        coordinator: AppCoordinator? = nil,
        activeScopeToken: (@MainActor () async throws -> String)? = nil,
        panel: NSWindow? = nil
    ) -> SnipCLIApplicationHandler {
        let coordinator = coordinator ?? AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true }, accessibilitySetupDefaults: defaults()
        )
        return SnipCLIApplicationHandler(
            model: model, coordinator: coordinator,
            syncedContentSettings: syncSettings ?? SyncedContentSettingsModel(mode: .iCloudSync),
            clipboardSyncSettings: clipboardSyncSettings,
            updates: SnipCLIApplicationUpdates(settings: UpdateChannelSettings(defaults: defaults())),
            librarySync: cloud,
            attachmentHandler: nil,
            activeScopeToken: activeScopeToken ?? { model.cliScopeToken },
            panel: { panel }
        )
    }

    @MainActor
    private func handle(
        _ action: SnipCLIApplicationAction, using handler: SnipCLIApplicationHandler,
        model: AppModel
    ) async throws -> SnipCLIReceipt {
        let request = SnipCLIRequest(action: .extended(.application(action)), scopeToken: model.cliScopeToken)
        return try await handler.handle(request, action: action)
    }
}

@MainActor
private final class ApplicationCLITransitionGate {
    private var entered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var resumeWaiter: CheckedContinuation<Void, Never>?

    func suspend() async {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { resumeWaiter = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func resume() {
        resumeWaiter?.resume()
        resumeWaiter = nil
    }
}

/// The persisted active store and the app's readiness reconcile, which adopts its library
/// and returns the model's token as the app does.
@MainActor
private final class ApplicationCLIActiveStore {
    private let model: AppModel
    private(set) var activeScope: SnipRecoveryScope?
    var opensLibrary = true

    init(model: AppModel) { self.model = model }

    func commit(_ scope: SnipRecoveryScope) { activeScope = scope }

    func reconcile() async throws -> String {
        guard opensLibrary else { throw SnipLibraryError.storeUnavailable }
        await model.replaceLibrary(InMemorySnipLibrary(snips: []), recoveryScope: activeScope)
        return model.cliScopeToken
    }
}

@MainActor
private final class ApplicationCLIRetryCounter {
    private(set) var count = 0

    func record() { count += 1 }
}

@MainActor
private final class ApplicationCLICloudEffects: LibrarySyncing {
    private let onRetry: @MainActor () async -> Void

    init(retry: @escaping @MainActor () async -> Void) { onRetry = retry }

    func retry() async { await onRetry() }
    func scheduleAfterLocalChange() async {}
}
