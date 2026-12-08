import AppKit
import ApplicationServices
import XCTest
@testable import Keeptide

@MainActor
final class OnboardingWindowTests: XCTestCase {
    func testDoneRunsOnlyItsInjectedActionOnce() throws {
        var dones = 0
        var libraries = 0
        let controller = makeController(done: { dones += 1 }, openLibrary: { libraries += 1 })
        let window = try XCTUnwrap(controller.window)
        controller.show()

        controller.finish(with: .done)
        _ = controller.windowShouldClose(window)

        XCTAssertEqual(dones, 1)
        XCTAssertEqual(libraries, 0)
    }

    func testClosingTheWindowMeansDoneExactlyOnce() throws {
        var dones = 0
        var libraries = 0
        let controller = makeController(done: { dones += 1 }, openLibrary: { libraries += 1 })
        let window = try XCTUnwrap(controller.window)
        controller.show()

        XCTAssertTrue(controller.windowShouldClose(window))
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        XCTAssertTrue(controller.windowShouldClose(window))

        XCTAssertEqual(dones, 1)
        XCTAssertEqual(libraries, 0)
    }

    func testOpenLibraryIsAnIndependentExplicitChoice() throws {
        var dones = 0
        var libraries = 0
        let controller = makeController(done: { dones += 1 }, openLibrary: { libraries += 1 })
        let window = try XCTUnwrap(controller.window)
        controller.show()

        controller.finish(with: .openLibrary)
        _ = controller.windowShouldClose(window)

        XCTAssertEqual(libraries, 1)
        XCTAssertEqual(dones, 0)
    }

    func testTheWelcomeSaysWhatKeeptideSavesAndOffersOpenLibraryAndDone() throws {
        var dones = 0
        var libraries = 0
        let controller = makeController(done: { dones += 1 }, openLibrary: { libraries += 1 })
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let saves = "Keeptide saves what you copy so you can find and reuse it."
        let skips = "Keeptide skips apps you ignore and content that apps mark as private, such as passwords from a "
            + "password manager."
        let elements = try swiftUIAccessibilityElements(in: content) { elements in
            elements.contains { self.text(of: $0)?.contains(saves) == true }
        }
        let described = elements.map { "\(self.role(of: $0) ?? "?") \(self.text(of: $0) ?? "")" }

        // It says what Keeptide saves and what it skips. There is nothing to start, pause or resume, and it never
        // speaks of recording.
        XCTAssertTrue(elements.contains { self.text(of: $0)?.contains(saves) == true }, "\(described)")
        XCTAssertTrue(elements.contains { self.text(of: $0)?.contains(skips) == true }, "\(described)")
        for word in ["record", "pause", "resume", "start"] {
            XCTAssertFalse(elements.contains { self.text(of: $0)?.localizedCaseInsensitiveContains(word) == true },
                           "\(word): \(described)")
        }
        // Its two buttons, in order: Open Library, then Done.
        let buttons = elements.filter { self.role(of: $0) == NSAccessibility.Role.button.rawValue }
        XCTAssertEqual(buttons.compactMap { self.text(of: $0) }, ["Open Library", "Done"], "\(described)")
        XCTAssertEqual(buttons.compactMap { self.accessibility($0, "accessibilityIdentifier") as? String },
                       ["OnboardingOpenLibrary", "OnboardingDone"])

        // Done is the default button: Return presses it.
        let returnKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: "\r", charactersIgnoringModifiers: "\r",
                                                       isARepeat: false, keyCode: UInt16(36)))
        XCTAssertTrue(window.performKeyEquivalent(with: returnKey))
        XCTAssertEqual(dones, 1)
        XCTAssertEqual(libraries, 0)
    }

    func testTheWelcomeSaysHowToTurnOnDirectPasteAndOffersTheOneThingToDoNow() throws {
        var current: DirectPasteAccessState?
        var turnOns = 0
        let directPaste = DirectPasteSettingsModel(setup: .deviceControl, read: { current }, turnOn: { turnOns += 1 })
        let controller = OnboardingWindowController(actions: OnboardingActions(done: {}, openLibrary: {}),
                                                    directPaste: directPaste, setActivationPolicy: { _ in })
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        controller.show()
        let content = try XCTUnwrap(window.contentView)
        func identified(_ identifier: String) -> (NSObject) -> Bool {
            { self.accessibility($0, "accessibilityIdentifier") as? String == identifier }
        }
        func press(_ element: NSObject) {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            XCTAssertTrue(element.responds(to: selector))
            _ = element.perform(selector)
        }
        func isEnabled(_ element: NSObject) -> Bool {
            guard element.responds(to: NSSelectorFromString("isAccessibilityEnabled")) else { return true }
            return element.value(forKey: "accessibilityEnabled") as? Bool ?? true
        }
        func turnOnIs(enabled: Bool) -> ([NSObject]) -> Bool {
            { $0.first(where: identified("OnboardingTurnOnDirectPaste")).map(isEnabled) == enabled }
        }
        // The window takes the height of what the guide says, once it changes, so that nothing is cut off.
        func fitsWhatItSays(_ step: String, line: UInt = #line) {
            let deadline = Date(timeIntervalSinceNow: 2)
            while abs(content.frame.height - content.fittingSize.height) > 1, Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            XCTAssertEqual(content.frame.height, content.fittingSize.height, accuracy: 1, step, line: line)
        }
        let list = "Privacy & Security › Device Control and Data Access"
        func namesTheList(_ elements: [NSObject]) -> Bool {
            elements.contains { self.text(of: $0)?.contains(list) == true }
        }

        // Before the library opens, the guide reads as when direct paste is off, its button not available yet.
        var elements = try swiftUIAccessibilityElements(in: content, until: turnOnIs(enabled: false))
        press(try XCTUnwrap(elements.first(where: identified("OnboardingTurnOnDirectPaste"))))
        XCTAssertEqual(turnOns, 0)
        fitsWhatItSays("before the library opens")
        let height = content.frame.height

        // Once it opens and direct paste is off, the button is available and nothing has moved. The steps name the
        // list System Settings shows on this Mac, and Turn On Direct Paste… does what Settings' does.
        current = .off
        directPaste.refresh()
        elements = try swiftUIAccessibilityElements(in: content, until: turnOnIs(enabled: true))
        let described = elements.map { "\(self.role(of: $0) ?? "?") \(self.text(of: $0) ?? "")" }
        XCTAssertTrue(namesTheList(elements), "\(described)")
        fitsWhatItSays("off")
        XCTAssertEqual(content.frame.height, height, accuracy: 0.5)
        press(try XCTUnwrap(elements.first(where: identified("OnboardingTurnOnDirectPaste"))))
        XCTAssertEqual(turnOns, 1)

        // Opening System Settings is not evidence that access changed. A fresh read that is still off keeps the same
        // truthful state and action.
        directPaste.refresh()
        elements = try swiftUIAccessibilityElements(in: content, until: turnOnIs(enabled: true))
        XCTAssertFalse(elements.contains(where: identified("OnboardingQuitToFinishDirectPaste")))
        fitsWhatItSays("still off after opening settings")

        // Then it is on: Return pastes, with nothing left to do.
        current = .on
        directPaste.refresh()
        elements = try swiftUIAccessibilityElements(in: content) { $0.contains(where: identified("OnboardingDirectPasteOn")) }
        XCTAssertTrue(elements.contains { self.text(of: $0) == OnboardingWords.directPasteOn })
        XCTAssertFalse(namesTheList(elements))
        XCTAssertEqual(elements.filter { self.role(of: $0) == NSAccessibility.Role.button.rawValue }
            .compactMap { self.text(of: $0) }, ["Open Library", "Done"])
        fitsWhatItSays("on")

        // Keeptide taken off the list while the welcome is open, the steps come back and the window grows to them.
        current = .off
        directPaste.refresh()
        elements = try swiftUIAccessibilityElements(in: content, until: turnOnIs(enabled: true))
        XCTAssertTrue(namesTheList(elements))
        fitsWhatItSays("off again")
    }

    func testFromMacOS27_3TheWelcomeNamesTheVerifiedSetupAndSaysWhatTheAccessIsFor() throws {
        let directPaste = DirectPasteSettingsModel(setup: .appProtectionOverride, read: { .off })
        directPaste.refresh()
        let controller = OnboardingWindowController(actions: OnboardingActions(done: {}, openLibrary: {}),
                                                    directPaste: directPaste, setActivationPolicy: { _ in })
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        controller.show()
        let content = try XCTUnwrap(window.contentView)
        func identified(_ identifier: String) -> (NSObject) -> Bool {
            { self.accessibility($0, "accessibilityIdentifier") as? String == identifier }
        }
        // The window takes the height of what the guide says: this macOS's guide is the longest.
        func fitsWhatItSays(_ step: String, line: UInt = #line) {
            let deadline = Date(timeIntervalSinceNow: 2)
            while abs(content.frame.height - content.fittingSize.height) > 1, Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            XCTAssertEqual(content.frame.height, content.fittingSize.height, accuracy: 1, step, line: line)
        }
        let setup = DirectPasteSetup.appProtectionOverride

        // The steps lead through System & App Protection Override to Override System Protections and the button that
        // confirms it; what the access is for answers the warnings macOS shows on the way.
        let elements = try swiftUIAccessibilityElements(in: content) {
            $0.contains(where: identified("OnboardingDirectPasteReassurance"))
        }
        let said = elements.compactMap { self.text(of: $0) }
        XCTAssertTrue(said.contains { $0.contains("Privacy & Security › System & App Protection Override, click +") },
                      "\(said)")
        XCTAssertTrue(said.contains { $0.contains("Click Override System Protections") }, "\(said)")
        XCTAssertTrue(said.contains { $0.contains("click Allow System & App Protection Override") }, "\(said)")
        XCTAssertTrue(said.contains(setup.reassurance), "\(said)")
        fitsWhatItSays("off")
    }

    func testTheWelcomeReadsWhatDirectPasteNeedsEachTimeItShows() throws {
        var current: DirectPasteAccessState?
        let directPaste = DirectPasteSettingsModel(read: { current })
        let controller = OnboardingWindowController(actions: OnboardingActions(done: {}, openLibrary: {}),
                                                    directPaste: directPaste, setActivationPolicy: { _ in })
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        current = .off
        controller.show()
        XCTAssertEqual(directPaste.state, .off)
        // Shown again, as from Show Welcome, after direct paste was turned on.
        current = .on
        controller.show()
        XCTAssertEqual(directPaste.state, .on)
    }

    func testEscapeIsDone() throws {
        var dones = 0
        var libraries = 0
        let controller = makeController(done: { dones += 1 }, openLibrary: { libraries += 1 })
        let window = try XCTUnwrap(controller.window)
        controller.show()
        addTeardownBlock { window.close() }

        // No button of the welcome takes Escape, so the key window sends cancelOperation up the responder chain from
        // whatever holds the keys, as it does for ⌘.: that is Done, and the welcome closes. The test host cannot make
        // the window key, so the test sends what the window would.
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil,
                                                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                    isARepeat: false, keyCode: UInt16(53)))
        XCTAssertFalse(window.performKeyEquivalent(with: escape))
        let keys = try XCTUnwrap(window.firstResponder)
        XCTAssertTrue(keys.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil))

        XCTAssertEqual(dones, 1)
        XCTAssertEqual(libraries, 0)
        XCTAssertFalse(window.isVisible)
    }

    func testClosingDoesNotHideTheDockWhenAnotherWindowStillNeedsIt() {
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = makeController(
            policies: { policies.append($0) },
            shouldRestoreAccessory: { false }
        )
        controller.show()
        controller.close()

        XCTAssertEqual(policies, [.regular])
    }

    func testLibraryParticipatesInTheRegularAccessoryWindowLifecycle() throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = LibraryWindowController(
            session: CaptureSession(),
            autosaveName: nil,
            setActivationPolicy: { policies.append($0) }
        )
        let window = try XCTUnwrap(controller.window)

        controller.show()
        controller.show()
        window.close()

        XCTAssertEqual(policies, [.regular, .accessory])
    }

    func testClosingThreeWindowsRestoresAccessoryOnlyAfterTheLastOne() throws {
        var policies: [NSApplication.ActivationPolicy] = []
        let policy: (NSApplication.ActivationPolicy) -> Void = { policies.append($0) }
        let settings = SettingsWindowController(
            preferences: QuickAccessPreferences(defaults: try makeDefaults()),
            setActivationPolicy: policy
        )
        let onboarding = makeController(policies: policy)
        let library = LibraryWindowController(
            session: CaptureSession(),
            autosaveName: nil,
            setActivationPolicy: policy
        )
        let settingsWindow = try XCTUnwrap(settings.window)
        let onboardingWindow = try XCTUnwrap(onboarding.window)
        let libraryWindow = try XCTUnwrap(library.window)
        settings.shouldRestoreAccessory = { !onboardingWindow.isVisible && !libraryWindow.isVisible }
        onboarding.shouldRestoreAccessory = { !settingsWindow.isVisible && !libraryWindow.isVisible }
        library.shouldRestoreAccessory = { !settingsWindow.isVisible && !onboardingWindow.isVisible }

        settings.show()
        onboarding.show()
        library.show()
        XCTAssertEqual(policies, [.regular, .regular, .regular])

        settingsWindow.close()
        XCTAssertEqual(policies, [.regular, .regular, .regular])
        onboardingWindow.close()
        XCTAssertEqual(policies, [.regular, .regular, .regular])
        libraryWindow.close()
        XCTAssertEqual(policies, [.regular, .regular, .regular, .accessory])
    }

    private func makeController(
        done: @escaping @MainActor () -> Void = {},
        openLibrary: @escaping @MainActor () -> Void = {},
        policies: @escaping (NSApplication.ActivationPolicy) -> Void = { _ in },
        shouldRestoreAccessory: @escaping () -> Bool = { true }
    ) -> OnboardingWindowController {
        OnboardingWindowController(
            actions: OnboardingActions(done: done, openLibrary: openLibrary),
            setActivationPolicy: policies,
            shouldRestoreAccessory: shouldRestoreAccessory
        )
    }

    /// Every element below `view` that VoiceOver could reach, SwiftUI's included, once `ready` finds what it needs.
    /// SwiftUI builds its elements only once an assistive client asks the app for anything, so the app's own
    /// accessibility element is asked for its role first. Where the test host may not use accessibility at all, the
    /// test is skipped.
    private func swiftUIAccessibilityElements(in view: NSView,
                                              until ready: ([NSObject]) -> Bool) throws -> [NSObject] {
        var role: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString,
                                                   &role)
        let deadline = Date(timeIntervalSinceNow: 5)
        var elements = accessibilityElements(below: view)
        while !ready(elements), Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            elements = accessibilityElements(below: view)
        }
        if !ready(elements), status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        return elements
    }

    /// The elements below `element`, depth first.
    private func accessibilityElements(below element: NSObject) -> [NSObject] {
        let children = (accessibility(element, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }
        return children.flatMap { [$0] + accessibilityElements(below: $0) }
    }

    /// An accessibility attribute of an element, asked for by its getter's name. SwiftUI's elements do not declare
    /// the accessibility protocol to Swift.
    private func accessibility(_ element: NSObject, _ getter: String) -> Any? {
        let selector = NSSelectorFromString(getter)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }

    private func role(of element: NSObject) -> String? {
        accessibility(element, "accessibilityRole") as? String
    }

    /// What an accessibility element says: its label, or its value where it has no label.
    private func text(of element: NSObject) -> String? {
        if let label = accessibility(element, "accessibilityLabel") as? String, !label.isEmpty { return label }
        return accessibility(element, "accessibilityValue") as? String
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "OnboardingWindowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }
}
