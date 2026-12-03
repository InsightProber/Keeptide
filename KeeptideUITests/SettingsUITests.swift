import XCTest

@MainActor
final class SettingsUITests: XCTestCase {
    func testEnglishSettingsKeepThePasteQueueShortcutSectionInEnglishWithAChineseSystemLanguage() {
        let (app, sessionID) = launchSettings(appleLanguages: "(zh-Hans)")
        defer { removeTestSession(sessionID, app: app) }
        let window = app.windows["KeeptideSettingsWindow"]
        XCTAssertTrue(window.waitForExistence(timeout: 8), app.debugDescription)
        app.tabs["Shortcuts"].click()

        let shortcutPage = app.scrollViews["ShortcutSettingsPage"]
        XCTAssertTrue(shortcutPage.waitForExistence(timeout: 3), window.debugDescription)
        XCTAssertTrue(shortcutPage.staticTexts["Quick Access"].exists, shortcutPage.debugDescription)
        XCTAssertTrue(shortcutPage.staticTexts["Paste Queue"].exists, shortcutPage.debugDescription)
        let picker = shortcutPage.descendants(matching: .any)["QueueCopyShortcutPicker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 3), shortcutPage.debugDescription)
        XCTAssertTrue(
            shortcutPage.staticTexts["Copy Selection to Queue"].exists
                || picker.label == "Copy Selection to Queue",
            shortcutPage.debugDescription
        )
        XCTAssertTrue(shortcutPage.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@",
            "Copy the current selection into the queue from another app",
            "Copy the current selection into the queue from another app"
        )).firstMatch.exists, shortcutPage.debugDescription)

        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "Settings-Shortcuts-English-With-Chinese-System-Language"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testSettingsExposeFivePagesAndTruthfulLocalOnlyCloudState() {
        let (app, sessionID) = launchSettings()
        defer { removeTestSession(sessionID, app: app) }
        XCTAssertTrue(app.windows["KeeptideSettingsWindow"].waitForExistence(timeout: 8))

        // The form can be taller than the bounded window on a small display.
        XCTAssertTrue(app.scrollViews["GeneralSettingsPage"].waitForExistence(timeout: 3))
        for title in ["General", "Shortcuts", "Privacy", "AI", "iCloud"] {
            XCTAssertTrue(app.tabs[title].exists, "Missing settings page \(title)")
        }
        app.tabs["iCloud"].click()
        let cloudPage = app.scrollViews["CloudSettingsPage"]
        let cloudDescription = cloudPage.staticTexts["CloudUnavailableTitle"]
        XCTAssertTrue(cloudDescription.waitForExistence(timeout: 3))
        // The native Form can expose separate or grouped static texts, with
        // their contents in AXValue instead of AXLabel.
        let cloudLabel = cloudDescription.label
        let cloudValue = cloudDescription.value as? String ?? ""
        XCTAssertTrue(cloudLabel.contains("iCloud is not available in this build")
                      || cloudValue.contains("iCloud is not available in this build"),
                      cloudDescription.debugDescription)
        let localExplanation = cloudPage.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@",
            "Your library is stored locally on this Mac.", "Your library is stored locally on this Mac."
        )).firstMatch
        XCTAssertTrue(localExplanation.exists, cloudPage.debugDescription)
        XCTAssertFalse(app.buttons["Sign In"].exists)
        XCTAssertFalse(app.switches["iCloud"].exists)
    }

    func testPrivacyPageManagesIgnoredAppsWithNoSwitchAndExplainsSnippetRetention() {
        let (app, sessionID) = launchSettings()
        defer { removeTestSession(sessionID, app: app) }
        XCTAssertTrue(app.windows["KeeptideSettingsWindow"].waitForExistence(timeout: 8))
        app.tabs["Privacy"].click()

        XCTAssertTrue(app.staticTexts["SavedSnippetRetentionExplanation"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches["CaptureEnabledToggle"].exists)
        let manage = app.buttons["ManageIgnoredApplicationsButton"]
        XCTAssertTrue(manage.exists)
        manage.click()
        // The sheet opens over Settings itself; the Library stays closed.
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "label BEGINSWITH %@ OR value BEGINSWITH %@", "Ignored Applications", "Ignored Applications"
        ))
            .firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(app.windows["KeeptideLibraryWindow"].exists, app.debugDescription)
    }

    private func launchSettings(appleLanguages: String? = nil) -> (XCUIApplication, UUID) {
        let sessionID = UUID()
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-testing", "--disable-global-hotkey", "--show-settings",
            "--capture-test-session", sessionID.uuidString,
        ]
        if let appleLanguages {
            app.launchArguments += ["-AppleLanguages", appleLanguages]
        }
        app.launch()
        return (app, sessionID)
    }

    private func removeTestSession(_ sessionID: UUID, app: XCUIApplication) {
        app.terminate()
        app.launchArguments = [
            "--ui-testing", "--disable-global-hotkey", "--show-library",
            "--capture-test-session", sessionID.uuidString,
            "--cleanup-capture-test-session",
        ]
        app.launch()
        defer { app.terminate() }
        let status = app.descendants(matching: .any)["CaptureStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 8), app.debugDescription)
        expectation(
            for: NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                             "Test session removed", "Test session removed"),
            evaluatedWith: status
        )
        waitForExpectations(timeout: 8)
    }
}
