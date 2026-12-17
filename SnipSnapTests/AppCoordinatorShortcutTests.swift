import XCTest
import SnipSnapCore
import AppKit
import Carbon.HIToolbox
import Synchronization
@testable import SnipSnap
@testable import SnipSnapPersistence

private final class ShortcutDiagnosticProbe: Sendable {
    private let recorded = Mutex<[AppDiagnosticEvent]>([])
    var recorder: AppDiagnosticRecorder {
        AppDiagnosticRecorder { [self] event in recorded.withLock { $0.append(event) } }
    }
    var events: [AppDiagnosticEvent] { recorded.withLock { $0 } }
}

extension AppCoordinatorTests {
    @MainActor
    func testShortcutStartupFailureRecordsItsOperationWithoutTheAlertMessage() {
        let events = ShortcutDiagnosticProbe()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults(), diagnostics: events.recorder)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            makeHotKeyManager: { _ in StubGlobalHotKeyManager(error: GlobalHotKeyError.registration(-9876)) },
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )

        coordinator.start()

        XCTAssertNotNil(model.presentedError)
        XCTAssertTrue(events.events.contains {
            $0.operation == "shortcut.register" && $0.errorCode == "shortcut.registrationFailed"
                && $0.outcome == .failed && $0.visibility == .user
        })
        XCTAssertFalse(events.events.map(\.line).joined().contains("-9876"))
    }

    @MainActor
    func testRecordingRejectsUnregisterableChordAndResumesPreviousShortcuts() throws {
        let settings = ShortcutSettings(defaults: defaults())
        let original = StubGlobalHotKeyManager()
        let failedCandidate = StubGlobalHotKeyManager(error: StubHotKeyError.registration)
        let resumed = StubGlobalHotKeyManager()
        var managers = [original, failedCandidate, resumed]
        let coordinator = AppCoordinator(
            model: AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults()),
            shortcutSettings: settings,
            makeHotKeyManager: { _ in managers.removeFirst() },
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        coordinator.start()
        let recorder = NSObject()
        ShortcutRecordingState.begin(recorder)
        defer { ShortcutRecordingState.end(recorder) }

        XCTAssertThrowsError(try coordinator.setShortcut(
            .keyChord(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey), keyLabel: "K"),
            for: .togglePanel
        ))
        XCTAssertEqual(settings.configuration, .snipSnapDefaults)

        ShortcutRecordingState.end(recorder)

        XCTAssertEqual(resumed.registeredConfigurations, [.snipSnapDefaults])
    }

    @MainActor
    func testRecordingReleasesGlobalKeyChordsAndRestoresThemAfterRecording() throws {
        let suiteName = "Snip SnapShortcutRecordingTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ShortcutSettings(defaults: defaults)
        let chord = ShortcutKeyChord(keyCode: kVK_ANSI_K, modifiers: controlKey | optionKey, keyLabel: "K")
        settings.save(try settings.candidate(setting: .keyChord(chord), for: .togglePanel))
        let coordinator = AppCoordinator(
            model: AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults),
            shortcutSettings: settings,
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let button = ShortcutRecorderButton.RecorderButton()
        let window = NSWindow()
        window.contentView = button
        defer { window.contentView = nil }
        var recorded: ShortcutTrigger?
        button.onRecord = {
            recorded = $0
            do {
                try coordinator.setShortcut($0, for: .togglePanel)
            } catch {
                XCTFail("Saving the recorded shortcut failed: \(error)")
            }
            XCTAssertTrue(chordIsAvailable(), "Saving must leave live chords suspended until recording ends")
        }

        func chordIsAvailable() -> Bool {
            var hotKey: EventHotKeyRef?
            let status = RegisterEventHotKey(
                chord.keyCode, chord.modifiers,
                EventHotKeyID(signature: 0x54455354, id: 1),
                GetApplicationEventTarget(), 0, &hotKey
            )
            if let hotKey { UnregisterEventHotKey(hotKey) }
            return status == noErr
        }
        guard chordIsAvailable() else {
            throw XCTSkip("The OS could not provide the integration test's chord")
        }
        coordinator.start()
        XCTAssertFalse(chordIsAvailable())

        button.performClick(nil)

        XCTAssertTrue(chordIsAvailable(), "The recorder must receive an already assigned global chord")
        button.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .option],
            timestamp: 1, windowNumber: window.windowNumber, context: nil,
            characters: "k", charactersIgnoringModifiers: "k", isARepeat: false,
            keyCode: UInt16(kVK_ANSI_K)
        )))

        XCTAssertEqual(recorded, .keyChord(chord))
        XCTAssertFalse(chordIsAvailable(), "Global chords must resume after recording")
        withExtendedLifetime(coordinator) {}
    }

    @MainActor
    func testFailedShortcutChangeRestoresThePreviousChord() throws {
        let suiteName = "Snip SnapShortcutRollbackTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let previous = ShortcutKeyChord.globalShortcutTestChord(keyCode: kVK_ANSI_I, keyLabel: "I")
        let occupied = ShortcutKeyChord.globalShortcutTestChord(keyCode: kVK_ANSI_O, keyLabel: "O")
        try requireAvailableChords(previous, occupied)
        let settings = ShortcutSettings(defaults: defaults)
        settings.save(try settings.candidate(setting: .keyChord(previous), for: .togglePanel))
        let coordinator = AppCoordinator(
            model: AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults),
            shortcutSettings: settings,
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        coordinator.start()
        XCTAssertFalse(previous.isAvailableToRegister)
        var occupant: EventHotKeyRef? = try XCTUnwrap(occupied.hold())
        defer { releaseHeldChord(&occupant) }

        XCTAssertThrowsError(try coordinator.setShortcut(.keyChord(occupied), for: .togglePanel)) { error in
            guard case GlobalHotKeyError.registration = error else {
                return XCTFail("Expected a registration failure, got \(error)")
            }
        }

        XCTAssertFalse(previous.isAvailableToRegister, "A failed change must restore the previous chord")
        XCTAssertEqual(settings.configuration.togglePanel, .keyChord(previous))
        withExtendedLifetime(coordinator) {}
    }

    @MainActor
    func testFailedShortcutInstallReleasesPartialManagerBeforeRollback() throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: repository, defaults: defaults())
        let suiteName = "Snip SnapShortcutRollbackTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ShortcutSettings(defaults: defaults)
        let original = StubGlobalHotKeyManager()
        let failedReplacement = StubGlobalHotKeyManager(error: StubHotKeyError.registration)
        let rollback = StubGlobalHotKeyManager()
        var managers = [original, failedReplacement, rollback]
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: settings,
            makeHotKeyManager: { _ in managers.removeFirst() },
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        coordinator.start()
        let custom = ShortcutTrigger.keyChord(
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: UInt32(controlKey | optionKey),
            keyLabel: "K"
        )

        XCTAssertThrowsError(try coordinator.setShortcut(custom, for: .togglePanel))
        XCTAssertEqual(original.unregisterCount, 1)
        XCTAssertEqual(failedReplacement.unregisterCount, 1)
        XCTAssertEqual(rollback.registeredConfigurations, [.snipSnapDefaults])
        XCTAssertEqual(settings.configuration, .snipSnapDefaults)
    }
}
