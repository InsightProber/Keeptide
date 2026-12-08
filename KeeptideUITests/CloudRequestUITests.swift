import AppKit
import XCTest

/// Requests to a cloud model from the result columns, against the synthetic providers a Debug build gives UI tests: the
/// question asked before a clip goes out, in quick access and in the library, the menus that choose the engine, and the
/// subtitle that names the model that made a result. Each test adds the synthetic Anthropic key in Settings › AI and
/// makes Anthropic Translation's engine. The key stays in the app's memory, the synthetic providers answer on this Mac,
/// and nothing reaches a provider or the Mac's keychain. The clips are synthetic: a test session is seeded with them,
/// the newest "Synthetic alpha note", which the synthetic provider translates as "Synthetic translation: " and the text.
///
/// Quick access takes keys without activating Keeptide, while XCUITest activates the app it types into, which takes the
/// keys from the panel where another app was active. So the panel is opened either over Settings, with Keeptide active,
/// and typed into directly, or over the test host with the synthetic global shortcut, and every key typed through the
/// host, which stays active, as in `DirectPasteHostUITests`.
@MainActor
final class CloudRequestUITests: XCTestCase {
    private let syntheticKey = "sk-ant-api03-synthetic-key-for-ui-tests-only-AbCd"
    /// The model Settings › AI chooses for Anthropic's translations, which the columns and menus name.
    private let model = "Claude Haiku 5.5"
    private var sessionID: UUID?
    private var application: XCUIApplication?
    private var host: XCUIApplication?

    override func tearDown() async throws {
        host?.terminate()
        if let sessionID, let application { removeTestSession(sessionID, app: application) }
        sessionID = nil
        application = nil
        host = nil
        try await super.tearDown()
    }

    // MARK: - Quick access

    func testThePanelAsksBeforeSendingAndReturnSends() {
        let app = launchTranslatingWithAnthropic()
        openQuickAccessOverSettings(app)

        // ⌘T on the newest clip, a text: the translation column asks first, with Send its default and "Don't ask again"
        // checked, and the subtitle says nothing is sent yet.
        app.typeKey("t", modifierFlags: .command)
        assertPanelStaysOpen(app)
        let question = sendQuestion("QuickAccess", in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(says(question, "Send this text to Anthropic?"), question.debugDescription)
        XCTAssertTrue(app.buttons["QuickAccessSend"].exists, question.debugDescription)
        XCTAssertTrue(app.buttons["QuickAccessCancelSending"].exists, question.debugDescription)
        let keep = app.checkBoxes["QuickAccessKeepAnswer"]
        XCTAssertTrue(keep.exists, question.debugDescription)
        XCTAssertEqual(keep.value as? Int, 1, keep.debugDescription)
        let column = app.descendants(matching: .any)["QuickAccessTranslation"]
        XCTAssertTrue(says(column, "Not sent yet"), column.debugDescription)

        // Return answers Send: the translation streams in, and the subtitle names the model that made it.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(question.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(translation(in: app).waitForExistence(timeout: 10), app.debugDescription)
        let subtitle = app.buttons["QuickAccessTranslationEngine"]
        XCTAssertTrue(waitUntil(subtitle, reads: "Translated with \(model)"), app.debugDescription)
    }

    func testTheBoxLeavesTheHostActiveAndEscapeAnswersDontSend() {
        // Each key goes through the host, which stays active while the panel takes it; XCUITest waits some ten seconds
        // for the host to handle each, so the test types few.
        executionTimeAllowance = 600
        let app = launchTranslatingWithAnthropic(withHost: true, syntheticHotKey: true)
        guard let host else { return XCTFail("The test host didn't launch") }
        let frames = openQuickAccessOverHost(host, app: app)
        XCTAssertTrue(clip(": Synthetic alpha note", in: frames).waitForExistence(timeout: 10), app.debugDescription)

        // ⌘T: the translation column asks first.
        host.typeKey("t", modifierFlags: .command)
        let question = sendQuestion("QuickAccess", in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)

        // Clearing "Don't ask again" in the panel, which never becomes the active window, leaves the host active. The
        // click is made through the host: XCUITest may activate the app a click is made through.
        let keep = app.checkBoxes["QuickAccessKeepAnswer"]
        XCTAssertTrue(keep.exists, question.debugDescription)
        click(keep, through: host)
        XCTAssertTrue(waitUntil(keep, hasValue: 0), keep.debugDescription)
        assertHostIsFrontmost()

        // The panel keeps its keys: Escape answers Don't Send, the question goes, and the column stays, its Translate
        // button back where the question was. Nothing is sent.
        host.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(question.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["QuickAccessTranslate"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(anyTranslation(in: app).exists, app.debugDescription)
        assertHostIsFrontmost()
    }

    func testATextThatLooksLikeAKeyIsAskedAboutWithDontSendItsDefault() {
        executionTimeAllowance = 600
        let app = launchTranslatingWithAnthropic(withHost: true, syntheticHotKey: true)
        guard let host else { return XCTFail("The test host didn't launch") }
        // The host copies a text with a synthetic key in it, which Keeptide keeps as the newest clip.
        host.activate()
        let write = host.buttons["Write Text With Key"]
        XCTAssertTrue(write.waitForExistence(timeout: 5), host.debugDescription)
        write.click()
        let written = NSPredicate(format: "value == %@", "Synthetic text with key written")
        expectation(for: written, evaluatedWith: host.staticTexts["Synthetic host status"])
        waitForExpectations(timeout: 5)

        let frames = openQuickAccessOverHost(host, app: app)
        XCTAssertTrue(clip(": Synthetic key", in: frames).waitForExistence(timeout: 10), app.debugDescription)
        // The panel may have listed the clips before the new one was kept, and stays on the clip it chose then. Nothing
        // is newer than the newest clip, so ← leaves the selection on it either way.
        host.typeKey(.leftArrow, modifierFlags: [])
        host.typeKey("t", modifierFlags: .command)
        let question = sendQuestion("QuickAccess", in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)
        // The question warns, and offers no "Don't ask again": its answer is about this text alone.
        XCTAssertTrue(says(question, "This text looks like it contains a password or key."), question.debugDescription)
        XCTAssertFalse(app.checkBoxes["QuickAccessKeepAnswer"].exists, question.debugDescription)

        // Return answers Don't Send, the default here: the Translate button is back, and nothing is sent.
        host.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(question.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["QuickAccessTranslate"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(anyTranslation(in: app).exists, app.debugDescription)
    }

    func testTranslateWithAndTheSubtitleListTheEngines() {
        let app = launchTranslatingWithAnthropic()
        openQuickAccessOverSettings(app)

        // ⌘K: Translate With lists the engines. Extract Text With lists the same ones, so its items are found in its
        // own submenu. Choosing the model translates with it, asking first.
        app.typeKey("k", modifierFlags: .command)
        assertPanelStaysOpen(app)
        let translateWith = app.menuItems["Translate With"]
        XCTAssertTrue(translateWith.waitForExistence(timeout: 5), app.debugDescription)
        translateWith.hover()
        XCTAssertTrue(waitUntilHittable(translateWith.menuItems["On This Mac"]), app.debugDescription)
        let claude = translateWith.menuItems[model]
        XCTAssertTrue(claude.isHittable, app.debugDescription)
        claude.click()
        let question = sendQuestion("QuickAccess", in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(translation(in: app).waitForExistence(timeout: 10), app.debugDescription)

        // The subtitle that names the model is the same menu, opened below it; Escape closes it and leaves the column.
        // The model's item is found by its name: Settings' engine menus, open behind the panel, list "On This Mac" too,
        // and name the model with its provider.
        let subtitle = app.buttons["QuickAccessTranslationEngine"]
        XCTAssertTrue(waitUntil(subtitle, reads: "Translated with \(model)"), app.debugDescription)
        subtitle.click()
        let modelItem = app.menuItems[model]
        XCTAssertTrue(waitUntilHittable(modelItem), app.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntilHittable(modelItem, is: false), app.debugDescription)
        XCTAssertTrue(translation(in: app).exists, app.debugDescription)
    }

    // MARK: - Library

    func testTheLibraryAsksBeforeSendingAndCommandReturnSends() {
        let app = launchTranslatingWithAnthropic(showsLibrary: true)
        closeSettings(in: app)
        openLibraryItem("Synthetic alpha note", in: app)

        app.typeKey("t", modifierFlags: .command)
        let question = sendQuestion("Library", in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(says(question, "Send this text to Anthropic?"), question.debugDescription)
        XCTAssertTrue(app.buttons["LibrarySend"].exists, question.debugDescription)
        XCTAssertTrue(app.checkBoxes["LibraryKeepAnswer"].exists, question.debugDescription)

        // ⌘Return answers as the default button does; Return belongs to the text being edited.
        app.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(question.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(translation(in: app).waitForExistence(timeout: 10), app.debugDescription)
        let subtitle = app.buttons["LibraryTranslationEngine"]
        XCTAssertTrue(waitUntil(subtitle, reads: "Translated with \(model)"), app.debugDescription)
    }

    func testTheItemMenuOffersTheEnginesAndAnswersAndEscapeIsDontSend() {
        let app = launchTranslatingWithAnthropic(showsLibrary: true)
        closeSettings(in: app)
        openLibraryItem("Synthetic alpha note", in: app)

        // Item › Translate With lists the engines, each named for assistive apps by where it translates. The menu bar's
        // items stay in the accessibility tree while their menu is closed, so whether one shows is told by whether it
        // can be clicked.
        let item = app.menuBars.menuBarItems["Item"]
        item.click()
        let translateWith = app.menuItems["ItemMenu-TranslateWith"]
        XCTAssertTrue(waitUntilHittable(translateWith), app.debugDescription)
        translateWith.hover()
        XCTAssertTrue(waitUntilHittable(app.menuItems["ItemMenu-TranslateWith-OnThisMac"]), app.debugDescription)
        XCTAssertTrue(app.menuItems["ItemMenu-TranslateWith-Anthropic"].isHittable, app.debugDescription)
        closeMenu(holding: translateWith, in: app)

        // While the column asks, the Item menu answers: Send to Anthropic, or Don't Send, which is chosen. The question
        // goes, nothing is sent, and the column stays, its Translate button back.
        app.typeKey("t", modifierFlags: .command)
        let question = sendQuestion("Library", in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)
        item.click()
        let send = app.menuItems["ItemMenu-SendResultRequest"]
        XCTAssertTrue(waitUntilHittable(send), app.debugDescription)
        XCTAssertEqual(send.title, "Send to Anthropic", send.debugDescription)
        let dontSend = app.menuItems["ItemMenu-DontSendResultRequest"]
        XCTAssertTrue(dontSend.isHittable, app.debugDescription)
        dontSend.click()
        XCTAssertTrue(question.waitForNonExistence(timeout: 8), app.debugDescription)
        let translate = app.buttons["LibraryTranslate"]
        XCTAssertTrue(translate.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(anyTranslation(in: app).exists, app.debugDescription)

        // Asked again with ⌘T, which leaves the keys with the list, as nothing was kept: Escape answers Don't Send
        // before it would close the column.
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(question.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(translate.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(anyTranslation(in: app).exists, app.debugDescription)
    }

    // MARK: - Helpers

    /// Launches Keeptide on a seeded test session with the synthetic providers and Settings open, adds the synthetic
    /// Anthropic key in Settings › AI, and makes Anthropic's model Translation's engine. Settings stays open. With
    /// `showsLibrary`, the library window opens too, behind Settings; with `withHost`, the test host for the session's
    /// pasteboard is launched first; with `syntheticHotKey`, the synthetic global shortcut is registered, to open
    /// quick access through the host.
    private func launchTranslatingWithAnthropic(showsLibrary: Bool = false, withHost: Bool = false,
                                                syntheticHotKey: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let sessionID = UUID()
        if withHost { launchSystemTestHost(sessionID: sessionID) }
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", syntheticHotKey ? "--synthetic-hotkey" : "--disable-global-hotkey",
                               "--show-settings", "--synthetic-cloud-models",
                               "--capture-test-session", sessionID.uuidString, "--seed-synthetic-clips"]
            + (showsLibrary ? ["--show-library"] : [])
        self.sessionID = sessionID
        application = app
        app.launch()

        XCTAssertTrue(app.windows["KeeptideSettingsWindow"].waitForExistence(timeout: 8), app.debugDescription)
        app.tabs["AI"].click()
        let status = app.descendants(matching: .any)["CloudProviderStatus-anthropic"]
        XCTAssertTrue(status.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["CloudProviderButton-anthropic"].click()
        let field = app.secureTextFields["APIKeyField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.click()
        field.typeText(syntheticKey)
        let connection = app.descendants(matching: .any)["ConnectionStatus"]
        XCTAssertTrue(waitUntil(connection, reads: "Connected."), app.debugDescription)
        app.buttons["AddAPIKeyDoneButton"].click()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "The sheet closes once the key is kept")

        // Chosen by typing, as menu items that share an action can share the identifier XCUITest clicks them by.
        let engine = app.menuButtons["EngineMenu-translate"]
        XCTAssertTrue(engine.waitForExistence(timeout: 5), app.debugDescription)
        engine.click()
        XCTAssertTrue(app.menuItems["Anthropic – \(model)"].waitForExistence(timeout: 5), app.debugDescription)
        app.typeText("Anthropic")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitUntil(engine, reads: "Anthropic – \(model)"), engine.debugDescription)
        return app
    }

    private func closeSettings(in app: XCUIApplication) {
        let settings = app.windows["KeeptideSettingsWindow"]
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5), app.debugDescription)
    }

    /// Opens quick access from the menu-bar menu, as the global shortcut is off, over Settings, with Keeptide active,
    /// and waits for the newest clip, which it opens on.
    private func openQuickAccessOverSettings(_ app: XCUIApplication) {
        let statusItem = app.menuBars.statusItems["Keeptide"]
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5), app.debugDescription)
        statusItem.click()
        let openQuickAccess = app.menuItems["ShortcutFallback"]
        XCTAssertTrue(openQuickAccess.waitForExistence(timeout: 5), app.debugDescription)
        openQuickAccess.click()
        XCTAssertTrue(app.dialogs["KeeptideQuickAccessPanel"].waitForExistence(timeout: 8), app.debugDescription)
        let newest = clip(": Synthetic alpha note", in: frames(in: app))
        XCTAssertTrue(newest.waitForExistence(timeout: 10), app.debugDescription)
    }

    /// Opens quick access over the host with the synthetic global shortcut, the host staying active, and returns its
    /// clips' frames.
    private func openQuickAccessOverHost(_ host: XCUIApplication, app: XCUIApplication) -> XCUIElementQuery {
        host.activate()
        let input = host.textFields["Synthetic input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5), host.debugDescription)
        input.click()
        pressSyntheticHotKey()
        XCTAssertTrue(app.dialogs["KeeptideQuickAccessPanel"].waitForExistence(timeout: 8), app.debugDescription)
        assertHostIsFrontmost()
        return frames(in: app)
    }

    private func frames(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any)["QuickAccessStrip"].descendants(matching: .any)
    }

    /// The frame of the clip whose label holds `title`: "<Kind>, <time>, from <App>, <footer>: <title>".
    private func clip(_ title: String, in frames: XCUIElementQuery) -> XCUIElement {
        frames.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    /// Selects the library's row titled `title`, once the library is ready.
    private func openLibraryItem(_ title: String, in app: XCUIApplication) {
        app.activate()
        let library = app.windows["KeeptideLibraryWindow"]
        XCTAssertTrue(library.waitForExistence(timeout: 8), app.debugDescription)
        let initialized = library.buttons["NewSnippet"]
        XCTAssertTrue(initialized.waitForExistence(timeout: 8), app.debugDescription)
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: initialized)
        waitForExpectations(timeout: 8)
        let row = app.staticTexts[title].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
        row.click()
    }

    /// Closes the open menu-bar menu that holds `menuItem`: Escape once, and again if a submenu took the first.
    private func closeMenu(holding menuItem: XCUIElement, in app: XCUIApplication) {
        app.typeKey(.escape, modifierFlags: [])
        if !waitUntilHittable(menuItem, is: false, timeout: 2) { app.typeKey(.escape, modifierFlags: []) }
        XCTAssertTrue(waitUntilHittable(menuItem, is: false), app.debugDescription)
    }

    /// The question a result column asks before a request goes out, in quick access or the library.
    private func sendQuestion(_ surface: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["\(surface)SendQuestion"]
    }

    /// The synthetic translation of the newest seeded clip, in a column's text.
    private func translation(in app: XCUIApplication) -> XCUIElement {
        app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Synthetic translation: Synthetic alpha note"))
            .firstMatch
    }

    /// Any synthetic translation, in a column's text.
    private func anyTranslation(in app: XCUIApplication) -> XCUIElement {
        app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Synthetic translation:")).firstMatch
    }

    /// Whether some element in `element` says `words`, in its label, its title or its whole value, as macOS may put a
    /// heading's or a label's words in any of them. A value is compared whole: check boxes, radio buttons and scrollers
    /// have numbers for values, which can't be searched for words.
    private func says(_ element: XCUIElement, _ words: String) -> Bool {
        element.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@ OR value == %@",
                                  words, words, words)).firstMatch
            .waitForExistence(timeout: 5)
    }

    private func waitUntil(_ element: XCUIElement, reads text: String) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                                timeout: 10) == .completed
    }

    private func waitUntil(_ element: XCUIElement, hasValue value: Int) -> Bool {
        let predicate = NSPredicate(format: "value == %d", value)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                                timeout: 5) == .completed
    }

    /// Waits until `element` can be clicked, or can't: one that doesn't exist can't, and is never asked whether it can.
    private func waitUntilHittable(_ element: XCUIElement, is hittable: Bool = true,
                                   timeout: TimeInterval = 5) -> Bool {
        let predicate = hittable
            ? NSPredicate(format: "exists == true AND hittable == true")
            : NSPredicate(format: "exists == false OR hittable == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                                timeout: timeout) == .completed
    }

    /// Fails, saying which app was in front, where the panel closed as the test typed into it.
    private func assertPanelStaysOpen(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        XCTAssertTrue(app.dialogs["KeeptideQuickAccessPanel"].exists,
                      "The panel closed as the test typed; frontmost: \(frontmost)", file: file, line: line)
    }

    /// Clicks `element`, in Keeptide's panel, where it is on the screen, through `host`, which is active.
    private func click(_ element: XCUIElement, through host: XCUIApplication) {
        let window = host.windows.firstMatch
        let target = element.frame
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: target.midX - window.frame.minX, dy: target.midY - window.frame.minY))
            .click()
    }

    private func assertHostIsFrontmost(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                       "io.github.insightprober.Keeptide.SystemTestHost", file: file, line: line)
    }

    /// The synthetic global shortcut, typed through the host, which stays active.
    private func pressSyntheticHotKey() {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        XCTAssertEqual(frontmost, "io.github.insightprober.Keeptide.SystemTestHost")
        XCUIApplication(bundleIdentifier: frontmost).typeKey("9", modifierFlags: [.command, .option, .control, .shift])
    }

    /// Launches the test host for the session's pasteboard, kept before it launches so that tearing down ends it.
    private func launchSystemTestHost(sessionID: UUID) {
        let hostURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("KeeptideSystemTestHost.app")
        let host = XCUIApplication(url: hostURL)
        host.launchArguments = ["--capture-test-session", sessionID.uuidString]
        self.host = host
        host.launch()
    }

    private func removeTestSession(_ sessionID: UUID, app: XCUIApplication) {
        app.terminate()
        app.launchArguments = ["--ui-testing", "--disable-global-hotkey", "--show-library", "--capture-test-session",
                               sessionID.uuidString, "--cleanup-capture-test-session"]
        app.launch()
        defer { app.terminate() }
        let status = app.descendants(matching: .any)["CaptureStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(waitUntil(status, reads: "Test session removed"), status.debugDescription)
    }
}
