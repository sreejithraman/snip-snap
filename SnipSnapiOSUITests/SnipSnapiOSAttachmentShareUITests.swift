import UIKit
import XCTest

extension SnipSnapiOSUITests {
    func testCopiesTextOnlySnip() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)

        try openCopyShareFixture(matching: "Copy text fixture", in: app)
        chooseDetailAction("copy-snip", in: app)

        assertCopyStatus("Copied", in: app)
    }

    func testCopiesFileOnlySnipAttachments() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)

        try openCopyShareFixture(matching: "notes.txt", in: app)
        chooseDetailAction("copy-attachments-snip", in: app)

        assertCopyStatus("Copied Attachments", in: app)
    }

    func testCopiesMixedSnipText() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)

        try openCopyShareFixture(matching: "Copy mixed fixture", in: app)
        chooseDetailAction("copy-text-snip", in: app)

        assertCopyStatus("Copied Text", in: app)
    }

    func testSharesMultipleSelectedSnips() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)
        returnToCollection(in: app)
        XCTAssertTrue(
            collectionRow(named: "Copy text fixture", in: app).waitForExistence(timeout: 5)
        )
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Copy text fixture", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Copy mixed fixture", in: app), in: app).tap()
        try visibleTouchCenter(of: app.buttons["selection-actions"], in: app).tap()
        let share = app.buttons["share-selection"]
        XCTAssertTrue(share.waitForExistence(timeout: 3))
        share.tap()

        XCTAssertTrue(activityView(in: app).waitForExistence(timeout: 5))
    }

    func testSharesSnipBackIntoSnipSnap() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)

        try openCopyShareFixture(matching: "Copy text fixture", in: app)
        chooseDetailAction("share-snip", in: app)
        XCTAssertTrue(activityView(in: app).waitForExistence(timeout: 5))

        let snipSnap = shareActivityCell(in: app)
        XCTAssertTrue(snipSnap.waitForExistence(timeout: 5))
        snipSnap.tap()
        assertShareExtensionStarted(in: app)

        let sharedText = app.textViews["share-text"]
        XCTAssertTrue(sharedText.waitForExistence(timeout: 5))
        XCTAssertEqual(sharedText.value as? String, "Copy text fixture")
        XCTAssertFalse(app.staticTexts["text.txt"].exists)
        XCTAssertFalse(app.otherElements["share-error"].exists)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Snip shared back into Snip Snap"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testSharePageShowsEveryListThenSaves() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        shareAppName = app.label
        let fixtureTabs = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'list-' AND label MATCHES %@",
            "(Work|Reading) Share [0-9A-Fa-f-]{36}"
        ))
        XCTAssertTrue(listControl(named: "Inbox", in: app).waitForExistence(timeout: 3))
        let leftoverLists = fixtureTabs.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(leftoverLists.isEmpty, "Remove these Share fixture lists from this Dev library before rerunning: \(leftoverLists)")
        let suffix = "Share \(UUID().uuidString)"
        let work = "Work \(suffix)"
        let reading = "Reading \(suffix)"
        let token = "share-page-check-dark-\(UUID().uuidString)"
        addTeardownBlock {
            await MainActor.run {
                SnipSnapiOSUITests.removeShareFixtures(work: work, reading: reading, token: token, in: app)
            }
        }
        createList(work, color: "red", in: app)
        createList(reading, in: app)
        XCTAssertEqual(fixtureTabs.count, 2, "The library must contain only this run's Share fixture lists.")

        // A failed Share run can leave Safari's extension sheet alive.
        let previousSafari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        if previousSafari.state != .notRunning { previousSafari.terminate() }
        let safari = shareURLFromSafari(token: token)
        assertShareExtensionStarted(in: safari)
        let sharedText = safari.textViews["share-text"]
        XCTAssertTrue(
            sharedText.waitForExistence(timeout: 10),
            "Share page did not open: \(safari.debugDescription)"
        )
        XCTAssertFalse(safari.otherElements["share-error"].exists)
        XCTAssertFalse(safari.descendants(matching: .any)["share-destination-picker"].exists)

        let page = XCTAttachment(screenshot: safari.screenshot())
        page.name = "Share page saves into a list"
        page.lifetime = .keepAlways
        add(page)

        let picker = safari.descendants(matching: .any)["share-list-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        let pickerQuery = safari.collectionViews.matching(
            NSPredicate(format: "identifier != %@", "activityCollectionView")
        )
        XCTAssertTrue(
            pickerQuery.firstMatch.waitForExistence(timeout: 5),
            "The list picker did not open: \(safari.debugDescription)"
        )
        XCTAssertEqual(pickerQuery.count, 1, "The destination menu must be unambiguous")
        let pickerList = pickerQuery.element
        for listName in ["Inbox", work, reading] {
            let option = revealSharePickerList(
                named: listName, in: pickerList, host: safari, towardBottom: listName != "Inbox"
            )
            XCTAssertTrue(
                option.waitForExistence(timeout: 5),
                "\(listName) is missing from the share picker: \(safari.debugDescription)"
            )
            XCTAssertTrue(option.isHittable, "\(listName) cannot be chosen in the share picker")
        }
        XCTAssertFalse(
            pickerList.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "Clipboard"))
                .firstMatch
                .exists
        )

        let pickerProof = XCTAttachment(screenshot: safari.screenshot())
        pickerProof.name = "Share page list picker shows every list"
        pickerProof.lifetime = .keepAlways
        add(pickerProof)

        revealSharePickerList(named: work, in: pickerList, host: safari, towardBottom: false).tap()
        let darkProof = XCTAttachment(screenshot: try darkShareScreenshot(in: safari, preview: sharedText))
        darkProof.name = "Share page with dark fixture appearance"
        darkProof.lifetime = .keepAlways
        add(darkProof)

        assertShareExtensionReportedLocalSave(in: safari)

        app.activate()
        let listTabCount = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "list-tab-")
        ).count
        let sharedLibraryScrollLimit = max(24, listTabCount * 2)
        revealCompactList(named: work, in: app, scrollLimit: sharedLibraryScrollLimit)
        let workList = listControl(named: work, in: app)
        XCTAssertTrue(workList.waitForExistence(timeout: 10))
        if !workList.isSelected { tapVisibleSelectorTab(workList, in: app) }
        XCTAssertTrue(libraryPage(named: work, in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(workList.isSelected)
        let workContents = listContents(for: workList, in: app)
        let saved = workContents.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", token)
        ).firstMatch
        XCTAssertTrue(
            saved.waitForExistence(timeout: 10),
            "The shared snip did not land in \(work): \(app.debugDescription)"
        )
        revealCompactList(named: "Inbox", in: app, scrollLimit: sharedLibraryScrollLimit)
        let inbox = compactListTab(named: "Inbox", in: app)
        XCTAssertGreaterThanOrEqual(
            inbox.frame.minX,
            0,
            "Inbox stayed off screen at \(inbox.frame)"
        )
        if !inbox.isSelected { tapVisibleSelectorTab(inbox, in: app) }
        expectation(
            for: NSPredicate(format: "selected == true"),
            evaluatedWith: inbox
        )
        waitForExpectations(timeout: 5)
        let inboxContents = listContents(for: inbox, in: app)
        XCTAssertFalse(
            inboxContents.buttons.matching(NSPredicate(format: "label CONTAINS %@", token)).firstMatch.exists,
            "The shared snip also appeared in Inbox."
        )
        revealCompactList(named: work, in: app, scrollLimit: sharedLibraryScrollLimit)
        if !workList.isSelected { tapVisibleSelectorTab(workList, in: app) }
        XCTAssertTrue(
            saved.waitForExistence(timeout: 10),
            "The shared snip was unavailable after returning to \(work): \(app.debugDescription)"
        )
        XCTAssertEqual(activeSnipRows(in: app).matching(NSPredicate(format: "label CONTAINS %@", token)).count, 1)
    }

    private static func removeShareFixtures(work: String, reading: String, token: String, in app: XCUIApplication) {
        app.terminate()
        app.launch()
        let inbox = app.buttons.matching(NSPredicate(
            format: "identifier == 'list-Inbox' OR (identifier BEGINSWITH 'list-tab-' AND label == 'Inbox')"
        )).firstMatch
        guard inbox.waitForExistence(timeout: 10) else {
            XCTFail("The Dev library did not finish launching for Share fixture cleanup.")
            return
        }
        let selector = app.descendants(matching: .any)["list-selector"]
        let tabs = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'list-tab-'"))
        let tabCount = tabs.count
        var failures: [String] = []

        for name in [reading, work] {
            let tab = app.buttons.matching(NSPredicate(
                format: "identifier == %@ OR (identifier BEGINSWITH 'list-tab-' AND label == %@)",
                "list-\(name)", name
            )).firstMatch
            guard tab.waitForExistence(timeout: 3) else { continue }
            defer {
                let close = app.buttons["list-management-close"]
                if close.isHittable { close.tap() }
            }

            if name == work, !removeSharedFixtureSnip(token, from: tab, named: work, in: app, tabCount: tabCount) {
                failures.append("Could not clear the saved Share fixture from \(work). Work was retained to keep it out of Inbox.")
                continue
            }

            let delete: XCUIElement
            if selector.exists {
                guard let panel = openShareFixtureListManager(in: app) else {
                    failures.append("Could not open the list manager to remove \(name).")
                    continue
                }
                delete = panel.buttons["Delete \(name)"]
                revealShareFixtureControl(delete, in: panel, tabCount: tabCount)
            } else {
                tab.press(forDuration: 0.7)
                delete = app.buttons["Delete List"]
            }
            guard delete.waitForExistence(timeout: 3), delete.isHittable else {
                failures.append("Could not reach the delete action for \(name).")
                continue
            }
            delete.tap()
            let confirmation = app.alerts["Delete \(name)?"]
            guard confirmation.waitForExistence(timeout: 3) else {
                failures.append("Could not confirm removal of \(name).")
                continue
            }
            confirmation.buttons["Delete List"].tap()
            if !tab.waitForNonExistence(timeout: 3) {
                failures.append("Share fixture list \(name) was not removed.")
            }
        }
        if !failures.isEmpty {
            XCTFail(failures.joined(separator: "\n"))
        }
    }

    private static func removeSharedFixtureSnip(
        _ token: String, from tab: XCUIElement, named work: String, in app: XCUIApplication, tabCount: Int
    ) -> Bool {
        let workPage = libraryPage(named: work, in: app)
        if !workPage.exists {
            let tabID = tab.identifier
            if tabID.hasPrefix("list-tab-") {
                guard let panel = openShareFixtureListManager(in: app) else { return false }
                let listID = tabID.dropFirst("list-tab-".count)
                let select = panel.buttons["list-management-select-\(listID)"]
                revealShareFixtureControl(select, in: panel, tabCount: tabCount)
                guard select.isHittable else { return false }
                select.tap()
            } else {
                tab.tap()
            }
        }
        guard workPage.waitForExistence(timeout: 3) else { return false }
        let fixture = app.buttons.matching(NSPredicate(
            format: "identifier MATCHES %@ AND enabled == true AND label CONTAINS %@",
            "snip-[0-9A-Fa-f-]{36}", token
        )).firstMatch
        guard fixture.exists else { return true }
        fixture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
        let delete = app.buttons["delete-context-snip"]
        guard delete.waitForExistence(timeout: 3) else { return false }
        delete.tap()
        return fixture.waitForNonExistence(timeout: 3)
    }

    private static func openShareFixtureListManager(in app: XCUIApplication) -> XCUIElement? {
        let panel = app.descendants(matching: .any)["list-management-panel"]
        if !panel.exists {
            let selected = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH 'list-tab-' AND selected == true"
            )).firstMatch
            selected.press(forDuration: 0.7)
        }
        return panel.waitForExistence(timeout: 3) ? panel : nil
    }

    private static func revealShareFixtureControl(_ control: XCUIElement, in panel: XCUIElement, tabCount: Int) {
        let list = panel.collectionViews.firstMatch
        for _ in 0..<tabCount {
            if control.isHittable { return }
            list.swipeUp()
        }
    }

    private func darkShareScreenshot(in safari: XCUIApplication, preview: XCUIElement) throws -> XCUIScreenshot {
        let frame = preview.frame
        let appFrame = safari.frame
        XCTAssertTrue(appFrame.contains(frame) && !frame.isEmpty, "The Share preview must be on screen.")
        let screenshot = safari.screenshot()
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let xScale = CGFloat(image.width) / appFrame.width
        let yScale = CGFloat(image.height) / appFrame.height
        // The editor's top inset is blank even when the fixture URL wraps into multiple lines.
        let background = CGRect(x: frame.minX + frame.width * 0.25, y: frame.minY + 2,
                                width: frame.width * 0.5, height: 4)
        let crop = try XCTUnwrap(image.cropping(to: CGRect(
            x: (background.minX - appFrame.minX) * xScale,
            y: (background.minY - appFrame.minY) * yScale,
            width: background.width * xScale,
            height: background.height * yScale
        ).integral))

        let sampleSize = 16
        var levels = [UInt8](repeating: 255, count: sampleSize * sampleSize)
        try levels.withUnsafeMutableBytes { pixels in
            let context = try XCTUnwrap(CGContext(
                data: pixels.baseAddress, width: sampleSize, height: sampleSize, bitsPerComponent: 8,
                bytesPerRow: sampleSize, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
        }
        let darkPercent = levels.filter { $0 < 96 }.count * 100 / levels.count
        if darkPercent < 75 {
            let mismatch = XCTAttachment(screenshot: screenshot)
            mismatch.name = "Share preview appearance mismatch"
            mismatch.lifetime = .keepAlways
            add(mismatch)
        }
        XCTAssertGreaterThanOrEqual(darkPercent, 75, "Expected a dark Share preview, observed \(darkPercent)% dark pixels.")
        return screenshot
    }

    private func shareActivityCell(in host: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(
            host.collectionViews["activityCollectionView"].waitForExistence(timeout: 15),
            "The system Share content did not start."
        )
        XCTAssertTrue(
            host.cells.matching(identifier: "shareCell").firstMatch.waitForExistence(timeout: 8),
            "The Share apps row did not appear."
        )
        let named = host.cells.matching(
            NSPredicate(format: "label == %@ OR label == %@", shareAppName, "Save to \(shareAppName)")
        ).firstMatch
        if !(named.exists && named.isHittable) {
            let more = host.descendants(matching: .any).matching(
                NSPredicate(format: "label == %@", "View More")
            ).firstMatch
            if more.exists && more.isHittable {
                more.tap()
            }
        }
        for _ in 0..<6 where !(named.exists && named.isHittable) {
            scrollShareApps(in: host, towardLeft: true)
        }
        for _ in 0..<6 where !(named.exists && named.isHittable) {
            scrollShareApps(in: host, towardLeft: false)
        }
        if !(named.exists && named.isHittable) {
            let hierarchy = XCTAttachment(string: "Expected activity: \(shareAppName) or Save to \(shareAppName)\n" + host.debugDescription)
            hierarchy.name = "Share activity hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
            let screenshot = XCTAttachment(screenshot: host.screenshot())
            screenshot.name = "Share activity discovery failure"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        return named
    }

    private func revealSharePickerList(
        named name: String,
        in menu: XCUIElement,
        host: XCUIApplication,
        towardBottom: Bool
    ) -> XCUIElement {
        let option = menu.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch
        for _ in 0..<32 {
            XCTAssertFalse(menu.buttons.matching(NSPredicate(format: "label == %@", "Clipboard")).firstMatch.exists)
            let scrollBar = menu.otherElements.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Vertical scroll bar")
            ).firstMatch
            // The menu's accessibility frame extends below its clipped popup.
            let viewport = scrollBar.exists
                ? CGRect(x: menu.frame.minX, y: scrollBar.frame.minY,
                         width: menu.frame.width, height: scrollBar.frame.height).intersection(host.frame)
                : menu.frame.intersection(host.frame)
            if option.exists && option.isHittable
                && viewport.contains(CGPoint(x: option.frame.midX, y: option.frame.midY)) {
                return option
            }
            guard scrollBar.exists else { return option }
            let gestureArea = viewport.insetBy(dx: 16, dy: 24)
            guard gestureArea.width > 44, gestureArea.height > 44 else {
                XCTFail("The share picker has no visible scroll area: \(host.debugDescription)")
                return option
            }
            let down = option.exists ? option.frame.midY > viewport.midY : towardBottom
            let origin = host.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(
                dx: gestureArea.midX - host.frame.minX,
                dy: gestureArea.minY + gestureArea.height * (down ? 0.75 : 0.25) - host.frame.minY
            ))
            let end = origin.withOffset(CGVector(
                dx: gestureArea.midX - host.frame.minX,
                dy: gestureArea.minY + gestureArea.height * (down ? 0.25 : 0.75) - host.frame.minY
            ))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTFail("Could not reveal \(name) in the share picker: \(host.debugDescription)")
        return option
    }

    private func scrollShareApps(in host: XCUIApplication, towardLeft: Bool) {
        let row = host.cells.matching(identifier: "shareCell")
        guard row.count > 1 else { return }
        let anchorFrame = row.element(boundBy: 1).frame
        let sheetFrame = activityView(in: host).frame
        let contentFrame = host.collectionViews["activityCollectionView"].frame
        XCTAssertEqual(contentFrame.width, sheetFrame.width, accuracy: 1)
        XCTAssertEqual(contentFrame.height, sheetFrame.height, accuracy: 1)
        // Remote Share content can report frames relative to its host sheet.
        let y = sheetFrame.minY + anchorFrame.midY - contentFrame.minY
        XCTAssertGreaterThan(y, sheetFrame.minY)
        XCTAssertLessThan(y, sheetFrame.maxY)
        let origin = host.frame.origin
        let start = host.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: sheetFrame.minX + sheetFrame.width * (towardLeft ? 0.8 : 0.2) - origin.x,
            dy: y - origin.y
        ))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(
            dx: sheetFrame.width * (towardLeft ? -0.6 : 0.6), dy: 0
        )))
    }

    func testShareExtensionImportsExactlyOnceWhileMainAppIsOpen() {
        assertShareExtensionImportsExactlyOnce(mainAppState: .open)
    }

    func testShareExtensionImportsExactlyOnceWhileMainAppIsClosed() {
        assertShareExtensionImportsExactlyOnce(mainAppState: .closed)
    }

    func testShareExtensionDefersExactlyOnceWhileMainStoreIsUnavailable() {
        assertShareExtensionImportsExactlyOnce(mainAppState: .unavailable)
    }

    func testAttachmentListImagePreviewAndSwipeDismiss() throws {
        continueAfterFailure = false
        let app = launchApp(withAttachments: true)
        let compactPreview = app.buttons["compact-attachment-preview-sample.png"]
        XCTAssertTrue(compactPreview.waitForExistence(timeout: 5))
        let rowProof = XCTAttachment(screenshot: app.screenshot())
        rowProof.name = "Attachment image preview in list"
        rowProof.lifetime = .keepAlways
        add(rowProof)
        try visibleTouchCenter(of: compactPreview, in: app).tap()
        let fullScreenImage = app.images["Image preview"]
        XCTAssertTrue(fullScreenImage.waitForExistence(timeout: 5))
        let fullScreenProof = XCTAttachment(screenshot: app.screenshot())
        fullScreenProof.name = "Full-screen attachment image"
        fullScreenProof.lifetime = .keepAlways
        add(fullScreenProof)
        fullScreenImage.swipeDown()
        XCTAssertTrue(fullScreenImage.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.buttons["dismiss-attachment-image"].waitForNonExistence(timeout: 3))
    }

    func testLocalAttachmentsPreviewRemoveAndSurviveRelaunch() throws {
        continueAfterFailure = false
        let storeName = "attachments-\(UUID().uuidString)"
        var app = launchApp(storeName: storeName, withAttachments: true)

        let compactPreview = app.buttons["compact-attachment-preview-sample.png"]
        XCTAssertTrue(compactPreview.waitForExistence(timeout: 5))
        try visibleTouchCenter(of: compactPreview, in: app).tap()
        let fullScreenImage = app.images["Image preview"]
        XCTAssertTrue(fullScreenImage.waitForExistence(timeout: 5))
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(fullScreenImage.waitForNonExistence(timeout: 3))

        try openAttachmentFixture(in: app)
        let imagePreview = app.buttons["attachment-row-sample.png"]
        XCTAssertTrue(imagePreview.waitForExistence(timeout: 5))
        let textPreview = app.buttons["attachment-row-notes.txt"]
        XCTAssertTrue(textPreview.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: imagePreview, in: app).tap()
        XCTAssertTrue(fullScreenImage.waitForExistence(timeout: 5))
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(fullScreenImage.waitForNonExistence(timeout: 3))

        try visibleTouchCenter(of: textPreview, in: app).tap()
        let preview = app.otherElements["QLPreviewControllerView"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        dismissQuickLook(preview, showing: "notes.txt", in: app)
        XCTAssertFalse(preview.waitForExistence(timeout: 3))

        let imageRow = app.buttons["attachment-row-sample.png"]
        XCTAssertTrue(imageRow.waitForExistence(timeout: 3))
        let removeAttachment = app.buttons["remove-attachment-sample.png"]
        XCTAssertTrue(removeAttachment.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: removeAttachment, in: app).tap()
        XCTAssertTrue(
            imageRow.waitForNonExistence(timeout: 3),
            "The editor did not remove the attachment before saving."
        )
        try saveSnipEdit(in: app)
        let savedRow = row(named: "Attachment fixture", in: app)
        XCTAssertTrue(savedRow.label.contains("notes.txt"))
        XCTAssertFalse(savedRow.label.contains("sample.png"))

        app.terminate()
        app = launchApp(storeName: storeName, withAttachments: true)
        try openAttachmentFixture(in: app)
        XCTAssertTrue(app.buttons["attachment-row-notes.txt"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["attachment-row-sample.png"].exists)
    }

    func testNativePickerAddReplacePreviewAndSaveWhenFixturesAreSeeded() throws {
        guard ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_PICKER_FIXTURES"] == "1"
        else {
            throw XCTSkip("Seed attachment-one.txt and attachment-two.txt in local Files to run.")
        }
        continueAfterFailure = false
        let app = launchApp(storeName: "picker-manual-\(UUID().uuidString)")
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("Picker flow")

        app.buttons["composer-add-attachments"].tap()
        app.buttons["Choose Files"].firstMatch.tap()
        pickFile(named: "attachment-one.txt", in: app)
        let added = app.buttons["composer-attachment-attachment-one.txt"]
        XCTAssertTrue(added.waitForExistence(timeout: 5))
        added.tap()
        let preview = app.otherElements["QLPreviewControllerView"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        dismissQuickLook(preview, showing: "attachment-one.txt", in: app)
        XCTAssertFalse(preview.waitForExistence(timeout: 3))

        app.buttons["composer-remove-attachment-attachment-one.txt"].tap()
        app.buttons["composer-add-attachments"].tap()
        app.buttons["Choose Files"].firstMatch.tap()
        pickFile(named: "attachment-two.txt", in: app)
        XCTAssertTrue(
            app.buttons["composer-attachment-attachment-two.txt"].waitForExistence(timeout: 5)
        )
        app.buttons["composer-send"].tap()
        XCTAssertTrue(
            app.buttons["compact-attachment-preview-attachment-two.txt"].waitForExistence(timeout: 5)
        )
    }

    /// The composer's Files picker allows several files, so a tapped file only selects it until Open. The
    /// picker takes a moment to present, so wait for the file or a way to reach it before choosing one.
    private func pickFile(named fileName: String, in app: XCUIApplication) {
        let url = URL(fileURLWithPath: fileName)
        let fileLabel = "\(url.deletingPathExtension().lastPathComponent), \(url.pathExtension)"
        let file = app.cells.matching(
            NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@", fileName, fileLabel)
        ).firstMatch
        let tabletLocalStorage = app.cells["DOC.sidebar.item.On My iPad"]
        let phoneLocalStorage = app.staticTexts["On My iPhone"]
        let browse = app.tabBars.buttons["Browse"].firstMatch
        let presented = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            file.exists || tabletLocalStorage.exists || phoneLocalStorage.exists || browse.exists
        }, object: nil)
        // A cold Files picker takes about 6 s to present; 10 s matches the suite's other Files picker opens.
        XCTAssertEqual(XCTWaiter.wait(for: [presented], timeout: 10), .completed, "The Files picker did not open.")
        if !file.exists {
            if tabletLocalStorage.exists {
                tabletLocalStorage.tap()
            } else if !phoneLocalStorage.exists {
                browse.tap()
            }
        }
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.tap()
        let open = app.buttons["Open"]
        XCTAssertTrue(open.waitForExistence(timeout: 3))
        open.tap()
    }

    /// QuickLook shows Done before it loads the file and ignores a tap on it until then, so wait for the
    /// file's title. Tapping the preview instead hides Done, and a swipe can't close a full-screen preview.
    private func dismissQuickLook(_ preview: XCUIElement, showing fileName: String, in app: XCUIApplication) {
        let title = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        XCTAssertTrue(preview.navigationBars[title].waitForExistence(timeout: 5), "QuickLook did not load \(fileName).")
        app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"].tap()
        if !preview.waitForNonExistence(timeout: 5) {
            attachUIState("QuickLook after Done", in: app)
            XCTFail("QuickLook did not close after Done.")
        }
    }

    private func activityView(in app: XCUIApplication) -> XCUIElement {
        app.otherElements["ActivityListView"]
    }

    private enum ShareProcessMainAppState: Equatable {
        case open
        case closed
        case unavailable
    }

    private func assertShareExtensionImportsExactlyOnce(
        mainAppState: ShareProcessMainAppState
    ) {
        continueAfterFailure = false
        let token = "snipsnap-share-process-\(UUID().uuidString)"
        var app = launchShareProcessApp(
            token: token,
            storeUnavailable: mainAppState == .unavailable
        )
        XCTAssertTrue(app.staticTexts["share-process-count"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts["share-process-count"].label, "0")
        if mainAppState == .closed {
            app.terminate()
        }

        let safari = shareURLFromSafari(token: token)
        assertShareExtensionStarted(in: safari)
        let shareText = safari.textViews["share-text"]
        XCTAssertTrue(
            shareText.waitForExistence(timeout: 8),
            "Safari found the \(shareAppName) activity, but its extension editor did not appear."
        )
        let loadedText = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", token),
            object: shareText
        )
        XCTAssertEqual(XCTWaiter.wait(for: [loadedText], timeout: 8), .completed)
        assertShareExtensionReportedLocalSave(in: safari)

        if mainAppState == .unavailable {
            app.terminate()
            app = launchShareProcessApp(token: token, repairStore: true)
        } else {
            app.activate()
        }
        assertShareProcessCount(1, in: app)

        safari.activate()
        app.activate()
        assertShareProcessCount(1, in: app)
    }

    private func launchShareProcessApp(
        token: String,
        storeUnavailable: Bool = false,
        repairStore: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SNIP_SNAP_UI_TEST_SHARE_EXTENSION_PROCESS"] = "1"
        app.launchEnvironment["SNIP_SNAP_UI_TEST_SHARE_TOKEN"] = token
        if storeUnavailable {
            app.launchEnvironment["SNIP_SNAP_UI_TEST_SHARE_STORE_UNAVAILABLE"] = "1"
        }
        if repairStore {
            app.launchEnvironment["SNIP_SNAP_UI_TEST_SHARE_STORE_REPAIR"] = "1"
        }
        app.launch()
        shareAppName = app.label
        waitForAppStartup(in: app)
        return app
    }

    private func shareURLFromSafari(token: String) -> XCUIApplication {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        guard let fixtureBase = ProcessInfo.processInfo.environment["SNIP_SNAP_SHARE_FIXTURE_URL"],
              var components = URLComponents(string: fixtureBase),
              components.scheme == "http", components.host == "127.0.0.1",
              let port = components.port, (1...65535).contains(port)
        else {
            XCTFail("Run Share tests through scripts/run.sh or scripts/release-matrix-tests.sh to supply their local fixture URL.")
            return safari
        }
        components.fragment = token
        guard let fixtureURL = components.url else {
            XCTFail("The supplied Share fixture URL is invalid.")
            return safari
        }
        safari.open(fixtureURL)
        let fixture = safari.staticTexts["Snip Snap Share Fixture"]
        XCTAssertTrue(fixture.waitForExistence(timeout: 15))
        let close = safari.buttons["Close"].firstMatch
        if close.waitForExistence(timeout: 2) {
            close.tap()
        }
        var share = safari.buttons["Share"].firstMatch
        if !share.waitForExistence(timeout: 3) {
            let more = safari.buttons["MoreMenuButton"].firstMatch
            XCTAssertTrue(
                more.waitForExistence(timeout: 5),
                "Safari did not expose its Share button or More menu."
            )
            more.tap()
            share = safari.buttons["Share"].firstMatch
        }
        if !share.waitForExistence(timeout: 12) {
            let more = safari.buttons["MoreMenuButton"].firstMatch
            if more.waitForExistence(timeout: 2) {
                more.tap()
            }
        }
        XCTAssertTrue(
            share.waitForExistence(timeout: 12),
            "Safari did not expose Share after retrying its menu."
        )
        share.tap()
        let activity = shareActivityCell(in: safari)
        XCTAssertTrue(
            activity.waitForExistence(timeout: 8),
            "Safari did not expose \(shareAppName) or Save to \(shareAppName)."
        )
        XCTAssertTrue(activity.isHittable, "The \(shareAppName) Share activity must be reachable.")
        activity.tap()
        return safari
    }

    private func assertShareExtensionStarted(in host: XCUIApplication) {
        let surface = host.descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier IN %@",
                ["share-loading", "share-text", "share-storage-unavailable", "share-error"]
            )
        ).firstMatch
        XCTAssertTrue(
            surface.waitForExistence(timeout: 15),
            "The selected \(shareAppName) extension did not present its interface."
        )
    }

    private func assertShareExtensionReportedLocalSave(in safari: XCUIApplication) {
        let save = safari.buttons["share-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 3))
        save.tap()
        XCTAssertTrue(
            safari.textViews["share-text"].waitForNonExistence(timeout: 8),
            "The extension did not report a completed local save to its host."
        )
        XCTAssertFalse(safari.otherElements["share-error"].exists)
    }

    private func assertShareProcessCount(_ expected: Int, in app: XCUIApplication) {
        let count = app.staticTexts["share-process-count"]
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", String(expected)),
            object: count
        )
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed)
    }
}
