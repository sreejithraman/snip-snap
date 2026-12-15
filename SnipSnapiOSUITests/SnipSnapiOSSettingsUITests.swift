import XCTest

extension SnipSnapiOSUITests {
    func testLibrarySelectorKeepsSavedSnipsAndDraftsInTheirAccountAfterRelaunch() {
        continueAfterFailure = false
        let app = launchApp(withAccounts: true)
        let selector = app.buttons["library-account-menu"]
        XCTAssertFalse(selector.exists)
        createSnip("Device only", in: app)
        let deviceSnip = collectionRow(named: "Device only", in: app)
        XCTAssertTrue(deviceSnip.waitForExistence(timeout: 5))
        let composer = app.descendants(matching: .any)["composer-text"].firstMatch
        composer.tap()
        composer.typeText("Device draft")
        openSettings(in: app)
        let addAccount = app.buttons["add-icloud-account"]
        XCTAssertTrue(addAccount.waitForExistence(timeout: 5))
        addAccount.tap()
        let field = app.textFields["account-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Work")
        app.buttons["Continue"].tap()
        XCTAssertTrue(selector.waitForExistence(timeout: 8))
        waitForAppStartup(in: app)
        XCTAssertFalse(deviceSnip.exists)
        createSnip("Work only", in: app)
        let workSnip = collectionRow(named: "Work only", in: app)
        XCTAssertTrue(workSnip.waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        waitForAppStartup(in: app)
        XCTAssertTrue(workSnip.waitForExistence(timeout: 5))
        XCTAssertFalse(deviceSnip.exists)
        selector.tap()
        let device = app.buttons.matching(NSPredicate(format: "label IN %@", ["This iPhone", "This iPad"])).firstMatch
        XCTAssertTrue(device.waitForExistence(timeout: 3))
        device.tap()
        XCTAssertTrue(deviceSnip.waitForExistence(timeout: 5))
        XCTAssertFalse(workSnip.exists)
        XCTAssertEqual(composer.value as? String, "Device draft")
    }

    func testHapticsPreferenceCanChangeAndSurvivesRelaunch() {
        continueAfterFailure = false
        let app = launchApp()
        openSettings(in: app)
        let haptics = app.switches["haptics-toggle"]
        XCTAssertTrue(haptics.waitForExistence(timeout: 3))
        let initial = haptics.value as? String
        XCTAssertEqual(initial, "1")
        toggle(haptics)
        let changed = NSPredicate(format: "value != %@", initial ?? "")
        expectation(for: changed, evaluatedWith: haptics)
        waitForExpectations(timeout: 3)
        let saved = haptics.value as? String

        app.terminate()
        app.launch()
        openSettings(in: app)
        XCTAssertTrue(haptics.waitForExistence(timeout: 3))
        XCTAssertEqual(haptics.value as? String, saved)
        if haptics.value as? String != "1" { toggle(haptics) }
        expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: haptics)
        waitForExpectations(timeout: 3)
    }

    func testSettingsOffersPrivacySafeDiagnosticLogActions() {
        continueAfterFailure = false
        let app = launchApp()
        openSettings(in: app)

        let diagnostics = app.buttons["diagnostics"]
        for _ in 0..<3 where !diagnostics.exists { app.swipeUp() }
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["share-diagnostic-log"].exists)
        diagnostics.tap()

        let share = app.buttons["share-diagnostic-log"]
        XCTAssertTrue(share.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["clear-diagnostic-log"].exists)
        XCTAssertTrue(app.switches["diagnostics-recording-toggle"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["diagnostic-log-range"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "exclude snip content and file names"
        )).firstMatch.exists)
    }

    func testDiagnosticRecordingChoiceSurvivesRelaunchAndCanResume() {
        continueAfterFailure = false
        let app = launchApp()
        func openDiagnostics() {
            openSettings(in: app)
            let diagnostics = app.buttons["diagnostics"]
            for _ in 0..<3 where !diagnostics.exists { app.swipeUp() }
            XCTAssertTrue(diagnostics.waitForExistence(timeout: 3))
            diagnostics.tap()
        }
        openDiagnostics()
        let recording = app.switches["diagnostics-recording-toggle"]
        XCTAssertTrue(recording.waitForExistence(timeout: 3))
        if recording.value as? String != "1" { toggle(recording) }
        expectation(for: NSPredicate(format: "value == '1' AND enabled == true"), evaluatedWith: recording)
        waitForExpectations(timeout: 5)
        toggle(recording)
        expectation(for: NSPredicate(format: "value == '0' AND enabled == true"), evaluatedWith: recording)
        waitForExpectations(timeout: 5)

        app.terminate()
        app.launch()
        openDiagnostics()
        expectation(for: NSPredicate(format: "value == '0' AND enabled == true"), evaluatedWith: recording)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(app.buttons["share-diagnostic-log"].isEnabled)
        toggle(recording)
        expectation(for: NSPredicate(format: "value == '1' AND enabled == true"), evaluatedWith: recording)
        waitForExpectations(timeout: 5)
    }

    func testSyncEnableReportsEveryAttachmentAboveTheSnipSnapLimit() {
        continueAfterFailure = false
        let app = launchApp(withSyncEnable: true, withLimitAttachments: true)
        XCTAssertTrue(app.staticTexts["Attachment fixture"].waitForExistence(timeout: 8))
        openSettings(in: app)

        toggle(app.switches["icloud-sync-toggle"])

        XCTAssertTrue(app.staticTexts["Couldn’t set up sync"].waitForExistence(timeout: 8))
        let firstDetail = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "over-limit-a.bin")
        ).firstMatch
        let secondDetail = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "over-limit-b.bin")
        ).firstMatch
        XCTAssertTrue(firstDetail.waitForExistence(timeout: 3))
        XCTAssertTrue(secondDetail.waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["icloud-sync-toggle"].exists)
        XCTAssertFalse(app.staticTexts["Sync on"].exists)
    }

    func testTurningSyncOnAndOffKeepsTheLocalLibrary() {
        continueAfterFailure = false
        let app = launchApp(withSyncEnable: true)
        createSnip("Keep this", in: app)
        let saved = collectionRow(named: "Keep this", in: app)
        XCTAssertTrue(saved.waitForExistence(timeout: 3))
        openSettings(in: app)
        let privacyPolicy = app.descendants(matching: .any)
            .matching(identifier: "privacy-policy")
            .firstMatch
        XCTAssertTrue(privacyPolicy.waitForExistence(timeout: 3))
        let initialSync = app.switches["icloud-sync-toggle"]
        XCTAssertTrue(initialSync.waitForExistence(timeout: 3))
        XCTAssertEqual(initialSync.value as? String, "0")
        XCTAssertFalse(app.staticTexts["Sync off"].exists)
        toggle(initialSync)
        expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: initialSync)
        waitForExpectations(timeout: 8)
        XCTAssertFalse(app.staticTexts["Sync on"].exists)
        XCTAssertTrue(app.switches["clipboard-sync-toggle"].isEnabled)
        app.buttons["Done"].tap()
        let inbox = listControl(named: "Inbox", in: app)
        if inbox.waitForExistence(timeout: 2) {
            inbox.tap()
        }
        XCTAssertTrue(saved.waitForExistence(timeout: 3), "Turning sync on must keep the local snip.")
        openSettings(in: app)

        let sync = app.switches["icloud-sync-toggle"]
        XCTAssertTrue(sync.waitForExistence(timeout: 3))
        XCTAssertEqual(sync.value as? String, "1")
        toggle(sync)

        let staleCopyAlert = app.alerts["Turn off sync?"]
        if staleCopyAlert.waitForExistence(timeout: 3) {
            staleCopyAlert.buttons["Turn off sync"].tap()
        }

        expectation(for: NSPredicate(format: "value == '0'"), evaluatedWith: sync)
        waitForExpectations(timeout: 8)
        XCTAssertFalse(app.staticTexts["Sync off"].exists)
        let clipboardSync = app.switches["clipboard-sync-toggle"]
        XCTAssertEqual(clipboardSync.value as? String, "0")
        XCTAssertFalse(clipboardSync.isEnabled)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "iCloud sync off keeps a local copy"
        proof.lifetime = .keepAlways
        add(proof)
        app.buttons["Done"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 3))
    }

    func testClipboardSyncConsentExplainsPreviouslySyncedFiles() {
        continueAfterFailure = false
        let app = launchApp(withSyncedContent: true)
        openSettings(in: app)
        let clipboardSync = app.switches["clipboard-sync-toggle"]
        XCTAssertTrue(clipboardSync.waitForExistence(timeout: 3))
        if clipboardSync.value as? String == "1" { toggle(clipboardSync) }
        toggle(clipboardSync)
        let alert = app.alerts["Sync clipboard history?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "Files that have synced"
        )).firstMatch.exists)
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "across your devices"
        )).firstMatch.exists)
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "already on this device will upload to iCloud"
        )).firstMatch.exists)
        alert.buttons["Cancel"].tap()
        XCTAssertEqual(clipboardSync.value as? String, "0")
    }

    func testSettingsKeepsNormalSyncQuietAndOffersBackups() {
        continueAfterFailure = false
        let app = launchApp(withSyncedContent: true)
        openSettings(in: app)

        let sync = app.switches["icloud-sync-toggle"]
        XCTAssertTrue(sync.waitForExistence(timeout: 3))
        XCTAssertEqual(sync.value as? String, "1")
        XCTAssertFalse(app.staticTexts["Sync on"].exists)
        XCTAssertFalse(app.staticTexts["sync-status"].exists)
        XCTAssertFalse(app.buttons["retry-icloud-sync"].exists)
        XCTAssertTrue(app.buttons["create-backup"].exists)
        XCTAssertTrue(app.buttons["import-backup"].exists)
    }

    func testEncryptedDataResetShowsThatTheLocalLibraryWasKept() {
        continueAfterFailure = false
        let app = launchApp(withSyncedContent: true, withEncryptedReset: true)
        openSettings(in: app)

        XCTAssertTrue(app.staticTexts["Sync turned off"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "your library is kept on this device"
        )).firstMatch.exists)
        XCTAssertTrue(app.switches["icloud-sync-toggle"].value as? String == "0")
    }

    func testReviewsRecoveredSnipAndListEdits() {
        continueAfterFailure = false
        let app = launchApp(withRecovery: true)
        let attention = app.buttons["needs-attention"]
        if !attention.waitForExistence(timeout: 1) {
            let actions = app.buttons["library-actions"]
            if actions.waitForExistence(timeout: 2) {
                actions.tap()
            } else {
                if app.buttons["BackButton"].exists {
                    app.buttons["BackButton"].tap()
                } else {
                    app.navigationBars.buttons.firstMatch.tap()
                }
            }
        }
        XCTAssertTrue(attention.waitForExistence(timeout: 5))
        attention.tap()

        let recoveredSnip = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Recovered text from this device")
        ).firstMatch
        XCTAssertTrue(recoveredSnip.waitForExistence(timeout: 3))
        recoveredSnip.tap()
        XCTAssertTrue(app.navigationBars["Recovered snip"].waitForExistence(timeout: 3))
        app.buttons["Use recovered"].tap()

        XCTAssertTrue(app.navigationBars["Needs attention"].waitForExistence(timeout: 3))
        let recoveredList = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Recovered Notes")
        ).firstMatch
        XCTAssertTrue(recoveredList.waitForExistence(timeout: 3))
        recoveredList.tap()
        XCTAssertTrue(app.navigationBars["Recovered list"].waitForExistence(timeout: 3))
        app.buttons["Use recovered"].tap()
        XCTAssertTrue(app.navigationBars["Needs attention"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        XCTAssertFalse(attention.waitForExistence(timeout: 2))
    }

    func testLibraryActionsOfferSyncOnlyWhileICloudIsEnabled() {
        continueAfterFailure = false
        let app = launchApp(withSyncEnable: true)
        app.buttons["library-actions"].tap()
        XCTAssertFalse(app.buttons["sync-icloud"].exists)
        app.buttons["settings"].tap()
        let sync = app.switches["icloud-sync-toggle"]
        XCTAssertTrue(sync.waitForExistence(timeout: 3))
        toggle(sync)
        expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: sync)
        waitForExpectations(timeout: 8)
        app.buttons["Done"].tap()

        app.buttons["library-actions"].tap()
        let syncAction = app.buttons["sync-icloud"]
        XCTAssertTrue(syncAction.waitForExistence(timeout: 3))
        XCTAssertTrue(syncAction.isEnabled)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Sync in library actions"
        proof.lifetime = .keepAlways
        add(proof)
        syncAction.tap()
        app.buttons["clipboard-tab"].tap()
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        app.buttons["library-actions"].tap()
        XCTAssertTrue(syncAction.waitForExistence(timeout: 3))
        XCTAssertEqual(syncAction.label, "Sync")
        XCTAssertTrue(syncAction.isEnabled)
        syncAction.tap()

        openSettings(in: app)
        XCTAssertEqual(sync.value as? String, "1")
        toggle(sync)
        let staleCopy = app.alerts["Turn off sync?"]
        if staleCopy.waitForExistence(timeout: 2) {
            staleCopy.buttons["Turn off sync"].tap()
        }
        expectation(for: NSPredicate(format: "value == '0'"), evaluatedWith: sync)
        waitForExpectations(timeout: 8)
        app.buttons["Done"].tap()
        app.buttons["library-actions"].tap()
        XCTAssertFalse(syncAction.exists)
    }
}
