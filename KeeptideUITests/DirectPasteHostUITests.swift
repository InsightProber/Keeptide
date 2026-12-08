import AppKit
import XCTest

/// Direct paste end to end: the panel opens over the system test host's paste receiver, and Return pastes the newest
/// seeded clip, "Synthetic alpha note", into it. A test session pastes only into the host. The receiver takes ⌘V from
/// the session's named pasteboard and shows how many pastes arrived, the last one's text and the modifiers it came
/// with.
///
/// Whether Keeptide may send ⌘V depends on whether this build has Accessibility access, which no test can grant. The
/// two paste tests skip when it has not, and the copy test skips when it has. Access cannot change during a run, so once
/// one test has opened the panel and seen which case this is, a later test that covers the other case skips before it
/// launches anything: opening the panel over the host takes some fifty seconds on CI.
///
/// Every key goes through the host, which stays in front, and no Keeptide element is clicked: that would activate
/// Keeptide. The panel takes the keys without activating Keeptide, so the host never sees them, and XCUITest waits
/// about ten seconds for each on CI. Each test types four such keys, well within the time `verify.sh` allows a test.
@MainActor
final class DirectPasteHostUITests: XCTestCase {
    private static let hostBundleIdentifier = "io.github.insightprober.Keeptide.SystemTestHost"
    private static let notAuthorized = "Direct paste is not authorized for this build. Grant Keeptide in System "
        + "Settings › Privacy & Security › Accessibility (Device Control and Data Access on macOS 27.0 to 27.2, "
        + "System & App Protection Override with Override System Protections from 27.3), then run again."
    private static let authorized = "Direct paste is authorized on this Mac; this test covers builds without it."
    /// Whether this build may paste directly, as the first test to open the panel found it; nil until one has.
    private static var directPasteAuthorized: Bool?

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

    func testReturnPastesOnceIntoTheHostWhenAuthorized() throws {
        if Self.directPasteAuthorized == false { throw XCTSkip(Self.notAuthorized) }
        let (app, host, primaryAction) = openPanelOverHost()
        guard primaryAction.hasPrefix("Paste into") else { throw XCTSkip(Self.notAuthorized) }

        // The panel is still open over the host as Return goes down.
        XCTAssertTrue(app.dialogs["KeeptideQuickAccessPanel"].exists, app.debugDescription)
        typeThroughHost(.return)

        assertOneCommandVReachedTheReceiver(app: app, host: host)
    }

    func testShiftReturnStillSendsOnlyCommandV() throws {
        if Self.directPasteAuthorized == false { throw XCTSkip(Self.notAuthorized) }
        let (app, host, primaryAction) = openPanelOverHost()
        guard primaryAction.hasPrefix("Paste into") else { throw XCTSkip(Self.notAuthorized) }

        // ⇧Return pastes the plain text, and ⌘V still goes with ⌘ alone: ⇧⌘V is Keeptide's own hot key and, in many
        // apps, Paste and Match Style. The panel is still open over the host as Return goes down.
        XCTAssertTrue(app.dialogs["KeeptideQuickAccessPanel"].exists, app.debugDescription)
        typeThroughHost(.return, modifierFlags: .shift)

        assertOneCommandVReachedTheReceiver(app: app, host: host)
    }

    func testWithoutAuthorizationReturnCopiesAndSendsNothing() throws {
        if Self.directPasteAuthorized == true { throw XCTSkip(Self.authorized) }
        let (app, host, primaryAction) = openPanelOverHost()
        guard primaryAction == "Copy" else { throw XCTSkip(Self.authorized) }

        typeThroughHost(.return)

        // The copy closes the panel. Its toast is gone by the time this test can look: XCUITest gives the host about
        // ten seconds to handle a key only the panel saw, and a UI test's toast stays four. QuickAccessUITests reads
        // the toast after a Return typed into Keeptide itself.
        XCTAssertTrue(app.dialogs["KeeptideQuickAccessPanel"].waitForNonExistence(timeout: 5), app.debugDescription)
        // Nothing is sent: two seconds on, no paste has reached the receiver.
        let count = host.staticTexts["ReceivedPasteCount"]
        let paste = expectation(for: NSPredicate(format: "value != %@", "0"), evaluatedWith: count)
        paste.isInverted = true
        waitForExpectations(timeout: 2)
        XCTAssertEqual(text(of: count), "0")
        // Copying activated nothing: the host is still in front before the Inspect click, which would bring it there.
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.hostBundleIdentifier)
        XCTAssertEqual(copiedText(host: host), "Synthetic alpha note")
    }

    func testOnlyDoubleClickingAQueuedItemPastesItExactlyOnceIntoTheRecordedHost() throws {
        continueAfterFailure = false
        let sessionID = UUID()
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--disable-global-hotkey", "--show-quick-access",
                               "--capture-test-session", sessionID.uuidString, "--seed-synthetic-clips"]
        self.sessionID = sessionID
        application = app
        app.launch()

        let panel = app.dialogs["KeeptideQuickAccessPanel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 8), app.debugDescription)
        let frames = app.descendants(matching: .any)["QuickAccessStrip"].descendants(matching: .any)
        let newest = frames.matching(NSPredicate(format: "label CONTAINS %@", ": Synthetic alpha note")).firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 10), app.debugDescription)
        newest.rightClick()
        let add = app.menuItems["QuickAccessAddToPasteQueue"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), app.debugDescription)
        add.click()
        let queue = app.descendants(matching: .any)["KeeptidePasteQueuePanel"].firstMatch
        XCTAssertTrue(queue.waitForExistence(timeout: 8), app.debugDescription)

        let hostURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("KeeptideSystemTestHost.app")
        let host = XCUIApplication(url: hostURL)
        host.launchArguments = ["--capture-test-session", sessionID.uuidString]
        self.host = host
        host.launch()
        let receiver = host.textViews["DirectPasteReceiver"]
        XCTAssertTrue(receiver.waitForExistence(timeout: 5), host.debugDescription)
        receiver.click()
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.hostBundleIdentifier)
        let queued = queue.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "PasteQueueEntry-")
        ).firstMatch
        XCTAssertTrue(queued.waitForExistence(timeout: 5), queue.debugDescription)
        XCTAssertTrue(queued.label.hasPrefix("Synthetic alpha note"), queue.debugDescription)

        clickNonactivatingQueueControl(queued, through: host)
        Thread.sleep(forTimeInterval: NSEvent.doubleClickInterval + 0.15)
        XCTAssertEqual(text(of: host.staticTexts["ReceivedPasteCount"]), "0")
        XCTAssertTrue(queued.exists, queue.debugDescription)
        clickNonactivatingQueueControl(queued, through: host, clickCount: 2)

        let count = host.staticTexts["ReceivedPasteCount"]
        let received = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: count)
        if XCTWaiter().wait(for: [received], timeout: 5) != .completed {
            let status = queue.staticTexts["PasteQueueStatus"]
            XCTAssertTrue(status.waitForExistence(timeout: 3), queue.debugDescription)
            let statusValue = status.value as? String ?? "<missing accessibility value>"
            XCTContext.runActivity(named: "Queue result: \(statusValue)") { _ in }
            XCTAssertEqual(text(of: count), "0")
            XCTAssertTrue(queued.exists, queue.debugDescription)
            if queue.staticTexts["PasteQueuePermissionNeeded"].exists {
                Self.directPasteAuthorized = false
                throw XCTSkip(Self.notAuthorized)
            }
            XCTAssertFalse(
                statusValue.contains("(noTarget)"),
                "The queue double-click lost its recorded target, possibly because XCUITest activated Keeptide: \(statusValue)"
            )
            XCTFail("The queued double-click neither reached the host nor reported notPermitted: \(statusValue)")
        }
        Self.directPasteAuthorized = true
        assertOneCommandVReachedTheReceiver(app: app, host: host, closing: queue)
        XCTAssertEqual(text(of: host.staticTexts["ReceivedPasteSequence"]), "1\t⌘\tSynthetic alpha note")
    }

    func testClosingQueueRestoresOrdinaryPasteOfAHostCopy() throws {
        continueAfterFailure = false
        let sessionID = UUID()
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--queue-shortcut-trial", "--disable-global-hotkey",
                               "--capture-test-session", sessionID.uuidString, "--seed-synthetic-clips", "--seed-paste-queue"]
        self.sessionID = sessionID
        application = app
        app.launch()

        let queue = app.descendants(matching: .any)["KeeptidePasteQueuePanel"].firstMatch
        let first = queue.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "A,")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10), queue.debugDescription)

        let hostURL = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("KeeptideSystemTestHost.app")
        let host = XCUIApplication(url: hostURL)
        host.launchArguments = ["--capture-test-session", sessionID.uuidString]
        self.host = host
        host.launch()
        let receiver = host.textViews["DirectPasteReceiver"]
        XCTAssertTrue(receiver.waitForExistence(timeout: 5), host.debugDescription)

        let close = queue.buttons["PasteQueueClose"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), queue.debugDescription)
        receiver.click()
        clickNonactivatingQueueControl(close, through: host)
        XCTAssertTrue(queue.waitForNonExistence(timeout: 5), app.debugDescription)

        host.buttons["Write Text"].click()
        receiver.click()
        host.typeKey(XCUIKeyboardKey("v"), modifierFlags: .command)
        let receivedText = host.staticTexts["ReceivedPasteText"]
        let received = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Synthetic Keeptide text"), object: receivedText)
        XCTAssertEqual(XCTWaiter().wait(for: [received], timeout: 5), .completed, host.debugDescription)
        XCTAssertEqual(text(of: host.staticTexts["ReceivedPasteCount"]), "1", host.debugDescription)
    }

    // MARK: - Helpers

    /// XCUITest activates an element's owning application before `XCUIElement.click()`. A real pointer click on the
    /// nonactivating queue panel does not, so the host should remain frontmost for both row and close clicks.
    /// Root the synthesized pointer in the already-frontmost host window, then offset to the control's live AX
    /// screen frame so XCTest does not activate Keeptide as an automation prerequisite.
    private func clickNonactivatingQueueControl(
        _ control: XCUIElement,
        through host: XCUIApplication,
        clickCount: Int = 1,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.hostBundleIdentifier,
                       file: file, line: line)

        XCTAssertTrue(control.exists, file: file, line: line)
        let controlFrame = control.frame
        XCTAssertTrue(controlFrame.width.isFinite && controlFrame.height.isFinite, file: file, line: line)
        XCTAssertGreaterThan(controlFrame.width, 1, file: file, line: line)
        XCTAssertGreaterThan(controlFrame.height, 1, file: file, line: line)

        let hostWindow = host.windows.firstMatch
        XCTAssertTrue(hostWindow.exists, host.debugDescription, file: file, line: line)
        let hostFrame = hostWindow.frame
        XCTAssertTrue(hostFrame.width.isFinite && hostFrame.height.isFinite, file: file, line: line)
        XCTAssertGreaterThan(hostFrame.width, 1, file: file, line: line)
        XCTAssertGreaterThan(hostFrame.height, 1, file: file, line: line)

        let controlCenter = CGPoint(x: controlFrame.midX, y: controlFrame.midY)
        let offsetFromHostOrigin = CGVector(
            dx: controlCenter.x - hostFrame.minX,
            dy: controlCenter.y - hostFrame.minY
        )
        let coordinate = hostWindow.coordinate(withNormalizedOffset: .zero).withOffset(offsetFromHostOrigin)
        if clickCount == 2 {
            coordinate.doubleClick()
        } else {
            coordinate.click()
        }

        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.hostBundleIdentifier,
                       "The pointer click activated Keeptide instead of behaving like its nonactivating panel.",
                       file: file, line: line)
    }

    /// Launches Keeptide on a fresh test session, then the host on the same session so that it is in front, and opens
    /// the panel over the host's paste receiver with the synthetic hot key. Returns what Return does: the label of the
    /// toolbar's button for it, such as "Copy" or "Paste into Keeptide System Test Host".
    ///
    /// The panel opens twice. One that opens before the library is ready has no paste target and only copies, so the
    /// first showing waits for the seeded clips and closes. The second records the host's window as its target and
    /// selects the newest clip.
    private func openPanelOverHost() -> (app: XCUIApplication, host: XCUIApplication, primaryAction: String) {
        continueAfterFailure = false
        let sessionID = UUID()
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--synthetic-hotkey", "--capture-test-session", sessionID.uuidString,
                               "--seed-synthetic-clips"]
        self.sessionID = sessionID
        application = app
        app.launch()
        let hostURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("KeeptideSystemTestHost.app")
        let host = XCUIApplication(url: hostURL)
        host.launchArguments = ["--capture-test-session", sessionID.uuidString]
        self.host = host
        host.launch()

        let receiver = host.textViews["DirectPasteReceiver"]
        XCTAssertTrue(receiver.waitForExistence(timeout: 5), host.debugDescription)
        let panel = app.dialogs["KeeptideQuickAccessPanel"]
        let frames = app.descendants(matching: .any)["QuickAccessStrip"].descendants(matching: .any)
        let newest = frames.matching(NSPredicate(format: "label CONTAINS %@", ": Synthetic alpha note")).firstMatch

        receiver.click()
        pressSyntheticHotKey()
        XCTAssertTrue(panel.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(newest.waitForExistence(timeout: 10), app.debugDescription)
        typeThroughHost(.escape)
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5), app.debugDescription)

        receiver.click()
        pressSyntheticHotKey()
        XCTAssertTrue(panel.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(newest.waitForExistence(timeout: 10), app.debugDescription)
        // The button shows only while a clip is selected, and then says what Return does. The result says which case
        // this run covers, whether it goes on or skips.
        let primaryAction = app.buttons["QuickAccessCopyButton"]
        XCTAssertTrue(primaryAction.waitForExistence(timeout: 5), app.debugDescription)
        let label = primaryAction.label
        XCTContext.runActivity(named: "Return does: \(label)") { _ in }
        if label.hasPrefix("Paste into") {
            Self.directPasteAuthorized = true
        } else if label == "Copy" {
            Self.directPasteAuthorized = false
        }
        return (app, host, label)
    }

    /// Types a key with the host in front, as the user would with the panel open over it.
    private func typeThroughHost(_ key: XCUIKeyboardKey, modifierFlags: XCUIElement.KeyModifierFlags = [],
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.hostBundleIdentifier,
                       file: file, line: line)
        host?.typeKey(key, modifierFlags: modifierFlags)
    }

    /// ⌃⌥⇧⌘9, the hot key a `--synthetic-hotkey` launch registers in place of the user's.
    private func pressSyntheticHotKey(file: StaticString = #filePath, line: UInt = #line) {
        typeThroughHost(XCUIKeyboardKey("9"), modifierFlags: [.command, .option, .control, .shift], file: file,
                        line: line)
    }

    /// One ⌘V, with ⌘ alone, reached the receiver and pasted the newest clip; two seconds on there is still only the
    /// one. The panel closed without a word, since sending ⌘V does not prove the target pasted, and the host is still
    /// in front.
    private func assertOneCommandVReachedTheReceiver(app: XCUIApplication, host: XCUIApplication,
                                                     closing panel: XCUIElement? = nil,
                                                     file: StaticString = #filePath, line: UInt = #line) {
        let count = host.staticTexts["ReceivedPasteCount"]
        let one = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: count)
        XCTAssertEqual(XCTWaiter().wait(for: [one], timeout: 5), .completed,
                       "Pastes received: \(text(of: count))\n\(host.debugDescription)", file: file, line: line)
        XCTAssertEqual(text(of: host.staticTexts["ReceivedPasteText"]), "Synthetic alpha note", file: file, line: line)
        XCTAssertEqual(text(of: host.staticTexts["ReceivedPasteModifiers"]), "⌘", file: file, line: line)
        let panel = panel ?? app.dialogs["KeeptideQuickAccessPanel"]
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5), app.debugDescription, file: file, line: line)
        // A toast would mean the clip was only copied. Such a toast may be gone by now, as after any key typed through
        // the host, but such a copy sends no ⌘V, and the count above would have stayed at zero.
        XCTAssertFalse(app.descendants(matching: .any)["CopyToastMessage"].waitForExistence(timeout: 2),
                       app.debugDescription, file: file, line: line)
        XCTAssertEqual(text(of: count), "1", file: file, line: line)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.hostBundleIdentifier,
                       file: file, line: line)
    }

    /// The text the session's pasteboard holds, as the host shows it when asked to inspect it.
    private func copiedText(host: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> String? {
        host.buttons["Inspect Synthetic Pasteboard"].click()
        let received = host.descendants(matching: .any)["ReceivedSyntheticText"]
        XCTAssertTrue(received.waitForExistence(timeout: 5), host.debugDescription, file: file, line: line)
        return received.value as? String
    }

    private func text(of element: XCUIElement) -> String {
        if let value = element.value as? String, !value.isEmpty { return value }
        return element.label
    }

    private func removeTestSession(_ sessionID: UUID, app: XCUIApplication) {
        app.terminate()
        app.launchArguments = ["--ui-testing", "--disable-global-hotkey", "--show-library", "--capture-test-session",
                               sessionID.uuidString, "--cleanup-capture-test-session"]
        app.launch()
        defer { app.terminate() }
        let status = app.descendants(matching: .any)["CaptureStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 8), app.debugDescription)
        let removed = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                  "Test session removed", "Test session removed")
        expectation(for: removed, evaluatedWith: status)
        waitForExpectations(timeout: 8)
    }
}
