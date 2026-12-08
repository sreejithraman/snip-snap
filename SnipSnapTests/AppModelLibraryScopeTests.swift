import XCTest
import SnipSnapCore
import Foundation
import AppKit
import Combine
import UniformTypeIdentifiers
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppModelTests {
    @MainActor
    func testCLIAddUsesLiveLibraryAndRecordsAgentContext() async throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: library, defaults: defaults())
        let request = SnipCLIRequest(
            action: .add(
                content: "Future improvement", list: nil,
                agentContext: SnipAgentContext(sessionTitle: "Current work")
            ),
            scopeToken: model.cliScopeToken
        )

        let receipt = try await model.handleCLIRequest(request)
        let saved = try await library.checkedSnapshot(sortedBy: .chronological)

        XCTAssertEqual(receipt.status, .success)
        XCTAssertEqual(receipt.resultSnipID, saved.snips.first?.id)
        XCTAssertEqual(saved.snips.first?.content, "Future improvement")
        XCTAssertEqual(saved.snips.first?.origin, .agent)
        XCTAssertEqual(saved.snips.first?.agentContextLabel, "Current work")
    }

    @MainActor
    func testCLIAddRejectsMissingNamedListWithoutSaving() async throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: library, defaults: defaults())
        let request = SnipCLIRequest(
            action: .add(content: "Future improvement", list: "Missing", agentContext: nil),
            scopeToken: model.cliScopeToken
        )

        do {
            _ = try await model.handleCLIRequest(request)
            XCTFail("A missing named destination must not silently become Inbox.")
        } catch SnipLibraryError.invalidList {}

        let saved = try await library.checkedSnapshot(sortedBy: .chronological)
        XCTAssertTrue(saved.snips.isEmpty)
    }

    @MainActor
    func testAppModelAcceptsAnInMemoryLibraryWithoutProductionStorage() async {
        let saved = Snip(content: "Already here", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [saved])
        let model = AppModel(library: library, defaults: defaults())
        let didFinishStartupLoad = await waitUntil {
            model.snips.map(\.id) == [saved.id]
        }

        XCTAssertTrue(didFinishStartupLoad)
        XCTAssertEqual(model.snips.map(\.id), [saved.id])
        let snapshotCallsBeforeAdd = await library.snapshotCallCount
        let didAdd = await model.add(content: "New", origin: .quickEntry)
        let addedContents = await library.addedContents
        let snapshotCallsAfterAdd = await library.snapshotCallCount
        XCTAssertTrue(didAdd)
        XCTAssertEqual(addedContents, ["New"])
        XCTAssertEqual(snapshotCallsAfterAdd, snapshotCallsBeforeAdd)
        XCTAssertEqual(Set(model.snips.map(\.content)), ["Already here", "New"])
    }

    @MainActor
    func testReplacingLibraryClearsVisibleOldContentAndLoadsRecoveryScope() async {
        let old = Snip(content: "Old collection", origin: .quickEntry)
        let recoveredValue = Snip(content: "Recovered copy", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: recoveredValue.id,
            currentSnipID: recoveredValue.id,
            recovered: recoveredValue,
            conflictingFields: [],
            state: .promoted
        )
        let oldLibrary = InMemorySnipLibrary(snips: [old])
        let freshLibrary = InMemorySnipLibrary(
            snips: [],
            recovery: SnipRecoverySnapshot(promotedSnips: [recovered])
        )
        let model = AppModel(library: oldLibrary, defaults: defaults())
        let loadedOldLibrary = await waitUntil { model.snips.map(\.id) == [old.id] }
        XCTAssertTrue(loadedOldLibrary)
        model.selection = [old.id]

        await model.replaceLibrary(
            freshLibrary,
            recoveryScope: SnipRecoveryScope("fresh-scope")
        )

        XCTAssertTrue(model.snips.isEmpty)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(model.recoverySnapshot.promotedSnips, [recovered])
    }

    @MainActor
    func testRefreshingTheSameCloudScopeKeepsTheInlineEditorMounted() async throws {
        let snip = Snip(content: "Saved text", origin: .quickEntry)
        let scope = SnipRecoveryScope("account-a-generation-a")
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(),
            recoveryScope: scope
        )
        await model.waitForInitialLoad()
        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertTrue(beganEditing)
        let sessionID = try XCTUnwrap(model.inlineEditSessionID)
        let refreshedLibrary = InMemorySnipLibrary(snips: [snip])

        await model.replaceLibrary(refreshedLibrary, recoveryScope: scope)

        XCTAssertEqual(model.editingID, snip.id)
        XCTAssertEqual(
            model.inlineEditSessionID, sessionID,
            "Remounting the editor discards its unsaved text and attachments."
        )
        let saved = await model.update(id: snip.id, content: "Unsaved text kept by the editor")
        XCTAssertTrue(saved)
        let refreshed = await refreshedLibrary.snapshot(sortedBy: .chronological)
        XCTAssertEqual(refreshed.snips.first?.content, "Unsaved text kept by the editor")
    }

    @MainActor
    func testReplacingCloudScopeClosesTheEditorEvenWhenTheSnipIDMatches() async {
        let snip = Snip(content: "Account A", origin: .quickEntry)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(),
            recoveryScope: SnipRecoveryScope("account-a-generation-a")
        )
        await model.waitForInitialLoad()
        let replacementScopes: [SnipRecoveryScope?] = [
            SnipRecoveryScope("account-a-generation-b"),
            SnipRecoveryScope("account-b-generation-a"),
            nil
        ]
        for scope in replacementScopes {
            let beganEditing = await model.beginEditing(snip.id)
            XCTAssertTrue(beganEditing)

            await model.replaceLibrary(InMemorySnipLibrary(snips: [snip]), recoveryScope: scope)

            XCTAssertNil(model.editingID)
        }
    }

    @MainActor
    func testRefreshingCloudScopeClosesAnEditorWhoseSnipWasDeleted() async {
        let snip = Snip(content: "Deleted remotely", origin: .quickEntry)
        let scope = SnipRecoveryScope("account-a-generation-a")
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(),
            recoveryScope: scope
        )
        await model.waitForInitialLoad()
        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertTrue(beganEditing)

        await model.replaceLibrary(InMemorySnipLibrary(snips: []), recoveryScope: scope)

        XCTAssertNil(model.editingID)
        XCTAssertTrue(model.snips.isEmpty)
    }

    @MainActor
    func testSyncedDeletionOfTheEditedSnipClosesTheEditor() async {
        let snip = Snip(content: "Deleted on another device", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [snip])
        let model = AppModel(library: library, defaults: defaults())
        await model.waitForInitialLoad()
        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertTrue(beganEditing)

        await library.deleteRemotely(snip.id)
        await model.reload()

        XCTAssertNil(model.editingID)
        XCTAssertTrue(model.snips.isEmpty)
        model.enterSearch()
        XCTAssertTrue(model.isSearchExpanded)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    @MainActor
    func testRecoveryReviewLoadsScopedAttentionRefreshesAndResolves() async throws {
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
        let library = InMemorySnipLibrary(
            snips: [current],
            recovery: SnipRecoverySnapshot(pendingSnips: [recovered])
        )
        let recoveryScope = SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)
        XCTAssertNotNil(recoveryScope)
        let model = AppModel(
            library: library,
            defaults: defaults(),
            recoveryScope: recoveryScope
        )

        await model.reload()
        XCTAssertEqual(model.needsAttentionCount, 1)
        XCTAssertEqual(model.pendingRecoveredSnips, [recovered])
        await library.replaceText("Changed while open", for: current.id)
        await model.reload()
        XCTAssertEqual(model.currentSnip(for: recovered)?.content, "Changed while open")

        let opened = await model.beginEditing(current.id)
        XCTAssertTrue(opened)
        let blocked = await model.resolveRecovery(recovered.id, choice: .useRecovered)
        XCTAssertFalse(blocked)
        let choicesBeforeEditingEnds = await library.recordedRecoveryChoices()
        XCTAssertTrue(choicesBeforeEditingEnds.isEmpty)
        XCTAssertEqual(model.editingID, current.id)
        model.cancelEditing()

        let resolved = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertTrue(resolved)
        let choices = await library.recordedRecoveryChoices()
        XCTAssertEqual(choices, [.keepCurrent])
        XCTAssertEqual(model.needsAttentionCount, 0)
    }
}
