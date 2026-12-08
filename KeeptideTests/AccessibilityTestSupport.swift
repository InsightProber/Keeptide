import AppKit
import SwiftUI
import XCTest

/// What VoiceOver can reach in a SwiftUI view hosted in a test window. SwiftUI's elements don't declare the
/// accessibility protocol to Swift, so what they say is asked of them by name.
@MainActor
enum AccessibilityTree {
    /// `view` in a window of its own, laid out, with whether accessibility answers the test host.
    static func host<V: View>(_ view: V, size: NSSize) -> (NSHostingView<V>, NSWindow, AXError) {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        var applicationRole: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),
                                                   kAXRoleAttribute as CFString, &applicationRole)
        return (hosting, window, status)
    }

    /// Every element below `element` that VoiceOver could reach, depth first.
    static func elements(in element: NSObject) -> [NSObject] {
        let children = (element.value(forKey: "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }
        return children.flatMap { [$0] + elements(in: $0) }
    }

    /// The element of `elements` with the accessibility identifier `identifier`, if one has it.
    static func identified(_ identifier: String, in elements: [NSObject]) -> NSObject? {
        elements.first { attribute(of: $0, "accessibilityIdentifier") as? String == identifier }
    }

    static func role(of element: NSObject) -> NSAccessibility.Role? {
        (element.value(forKey: "accessibilityRole") as? String).map(NSAccessibility.Role.init(rawValue:))
    }

    /// What VoiceOver names an element by: its label, or where it has none, the text of the element that titles it.
    static func name(of element: NSObject) -> String? {
        if let label = element.value(forKey: "accessibilityLabel") as? String, !label.isEmpty { return label }
        guard let title = attribute(of: element, "accessibilityTitleUIElement") as? NSObject else { return nil }
        if let label = title.value(forKey: "accessibilityLabel") as? String, !label.isEmpty { return label }
        return attribute(of: title, "accessibilityValue") as? String
    }

    /// Whether an element reads `text` in its label, value or title.
    static func reads(_ text: String) -> (NSObject) -> Bool {
        { element in
            ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"].contains {
                (attribute(of: element, $0) as? String)?.contains(text) == true
            }
        }
    }

    /// Whether VoiceOver can use an element.
    static func isEnabled(_ element: NSObject) -> Bool {
        element.value(forKey: "accessibilityEnabled") as? Bool ?? true
    }

    /// Presses an accessibility element, as VoiceOver does.
    static func press(_ element: NSObject, file: StaticString = #filePath, line: UInt = #line) {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(element.responds(to: selector), file: file, line: line)
        _ = element.perform(selector)
    }

    /// An accessibility attribute asked for by its getter's name, or nil where the element has no such getter.
    static func attribute(of element: NSObject, _ getter: String) -> Any? {
        let selector = NSSelectorFromString(getter)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }

    /// Runs the main run loop in short turns until `condition` holds or five seconds have passed, and says which.
    static func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return true
    }
}
