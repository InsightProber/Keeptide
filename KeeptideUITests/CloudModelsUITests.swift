import XCTest

/// Settings › AI's Cloud Models section, against the synthetic providers a Debug build gives UI tests: a key is added,
/// said to connect, chosen as Translation's engine, kept and removed, and a rejected key is said as such and nothing is
/// kept. Keys stay in the app's memory, and nothing reaches a provider or the Mac's keychain; the keys are synthetic.
@MainActor
final class CloudModelsUITests: XCTestCase {
    private let syntheticKey = "sk-ant-api03-synthetic-key-for-ui-tests-only-AbCd"
    private let rejectedKey = "sk-ant-api03-rejected-key-for-ui-tests-only-AbCd"

    func testAKeyIsAddedCheckedKeptAndRemoved() {
        let (app, sessionID) = launchSettings()
        defer { removeTestSession(sessionID, app: app) }
        let status = openCloudModels(in: app)
        XCTAssertTrue(reads(status, "Not Set Up"), status.debugDescription)

        app.buttons["CloudProviderButton-anthropic"].click()
        let field = app.secureTextFields["APIKeyField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.click()
        field.typeText(syntheticKey)

        let connection = app.descendants(matching: .any)["ConnectionStatus"]
        XCTAssertTrue(waitUntil(connection, reads: "Connected. 2 models available."), app.debugDescription)
        let done = app.buttons["AddAPIKeyDoneButton"]
        XCTAssertTrue(done.isEnabled)
        done.click()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "The sheet closes once the key is kept")
        let connected = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "Connected, 2 models", "Connected, 2 models"
        )).firstMatch
        XCTAssertTrue(connected.waitForExistence(timeout: 5), app.debugDescription)

        // With a key, Translation offers the provider as its engine; choosing it says what is sent to it.
        let engine = app.menuButtons["EngineMenu-translate"]
        XCTAssertTrue(engine.waitForExistence(timeout: 5), app.debugDescription)
        engine.click()
        let anthropic = app.menuItems["Anthropic – Claude Haiku 5.5"]
        XCTAssertTrue(anthropic.waitForExistence(timeout: 5), app.debugDescription)
        // Chosen by typing, as menu items that share an action can share the identifier XCUITest clicks them by.
        app.typeText("Anthropic")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitUntil(engine, reads: "Anthropic – Claude Haiku 5.5"), engine.debugDescription)
        let sentWhenAsked = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "send the text you ask them to translate",
            "send the text you ask them to translate"
        )).firstMatch
        XCTAssertTrue(sentWhenAsked.waitForExistence(timeout: 5), app.debugDescription)

        app.buttons["CloudProviderButton-anthropic"].click()
        let key = app.descendants(matching: .any)["EditedAPIKey"]
        XCTAssertTrue(key.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(reads(key, "API key ending in AbCd"), key.debugDescription)
        app.buttons["RemoveKeyButton"].click()
        let remove = app.sheets.buttons["Remove"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        remove.click()
        XCTAssertTrue(key.waitForNonExistence(timeout: 5), "The sheet closes once the key is removed")
        XCTAssertTrue(connected.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(waitUntil(status, reads: "Not Set Up"), status.debugDescription)
        // Without the key, the task is back on this Mac, which its row names again.
        XCTAssertTrue(engine.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(sentWhenAsked.waitForNonExistence(timeout: 5), app.debugDescription)
    }

    func testARejectedKeyIsSaidAndNothingIsKept() {
        let (app, sessionID) = launchSettings()
        defer { removeTestSession(sessionID, app: app) }
        let status = openCloudModels(in: app)

        let addKey = app.buttons["AddAPIKeyButton"]
        scrollIntoView(addKey, in: app)
        XCTAssertTrue(addKey.isHittable, app.debugDescription)
        addKey.click()
        let field = app.secureTextFields["APIKeyField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.click()
        field.typeText(rejectedKey)

        let connection = app.descendants(matching: .any)["ConnectionStatus"]
        XCTAssertTrue(waitUntil(connection, reads: "Anthropic didn't accept this key."), app.debugDescription)
        XCTAssertFalse(app.buttons["AddAPIKeyDoneButton"].isEnabled)
        app.buttons["AddAPIKeyCancelButton"].click()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "The sheet closes")
        XCTAssertTrue(waitUntil(status, reads: "Not Set Up"), status.debugDescription)
    }

    /// Opens Settings › AI and finds Anthropic's row, whose status the tests read.
    private func openCloudModels(in app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.windows["KeeptideSettingsWindow"].waitForExistence(timeout: 8))
        app.tabs["AI"].click()
        let status = app.descendants(matching: .any)["CloudProviderStatus-anthropic"]
        XCTAssertTrue(status.waitForExistence(timeout: 5), app.debugDescription)
        return status
    }

    /// Whether `element` reads `text` in its label or value, as a native form puts a text's words in either.
    private func reads(_ element: XCUIElement, _ text: String) -> Bool {
        element.label.contains(text) || (element.value as? String)?.contains(text) == true
    }

    private func waitUntil(_ element: XCUIElement, reads text: String) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                                timeout: 10) == .completed
    }

    /// Scroll the settings form until the provider action is visible.
    private func scrollIntoView(_ element: XCUIElement, in app: XCUIApplication) {
        let scrollView = app.windows["KeeptideSettingsWindow"].scrollViews.firstMatch
        guard scrollView.waitForExistence(timeout: 3) else { return }
        for _ in 0..<8 where !element.isHittable {
            scrollView.scroll(byDeltaX: 0, deltaY: -220)
        }
    }

    private func launchSettings() -> (XCUIApplication, UUID) {
        let sessionID = UUID()
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-testing", "--disable-global-hotkey", "--show-settings", "--synthetic-cloud-models",
            "--capture-test-session", sessionID.uuidString,
        ]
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
        XCTAssertTrue(waitUntil(status, reads: "Test session removed"), status.debugDescription)
    }
}
