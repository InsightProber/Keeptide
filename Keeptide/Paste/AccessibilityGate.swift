import AppKit
import Carbon

enum DirectPasteKeystroke {
    /// One Command shortcut down and up, and the source that holds back local keys while they are posted.
    static func make(keyCode: CGKeyCode) -> (source: CGEventSource, down: CGEvent, up: CGEvent)? {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return nil }
        // Keys typed during the suppression interval after each post are held back; mouse and
        // system-defined events still pass.
        source.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitSystemDefinedEvents],
                                                          state: .eventSuppressionStateSuppressionInterval)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return nil }
        // Exactly ⌘, whatever modifiers the user is holding.
        down.flags = .maskCommand
        up.flags = .maskCommand
        return (source, down, up)
    }

    static func post(keyCode: CGKeyCode, to pid: pid_t) -> Bool {
        guard let keystroke = make(keyCode: keyCode) else { return false }
        withExtendedLifetime(keystroke.source) {
            keystroke.down.postToPid(pid)
            keystroke.up.postToPid(pid)
        }
        return true
    }
}

/// Whether Keeptide can paste directly, as Settings and the panel say it.
enum DirectPasteAccessState: Equatable, Sendable {
    /// This run of Keeptide may send ⌘V to any app.
    case on
    case off
}

/// How System Settings lets Keeptide send the ⌘C and ⌘V shortcuts it needs on this Mac, which changed twice:
/// - up to macOS 26, Keeptide is turned on in the Accessibility list under Privacy & Security;
/// - macOS 27 renamed that list Device Control and Data Access;
/// - macOS 27.3 renamed it System & App Protection Override. There an app is added with + and granted Override System
///   Protections so Keeptide can verify the permission before sending either shortcut.
/// The settings link opens the list in each.
enum DirectPasteSetup: Equatable, Sendable {
    case accessibility
    case deviceControl
    case appProtectionOverride

    static var current: DirectPasteSetup { DirectPasteSetup(ProcessInfo.processInfo.operatingSystemVersion) }

    init(_ version: OperatingSystemVersion) {
        switch (version.majorVersion, version.minorVersion) {
        case (..<27, _): self = .accessibility
        case (27, ..<3): self = .deviceControl
        default: self = .appProtectionOverride
        }
    }

    var listName: String {
        switch self {
        case .accessibility: "Accessibility"
        case .deviceControl: "Device Control and Data Access"
        case .appProtectionOverride: "System & App Protection Override"
        }
    }

    var path: String { "System Settings › Privacy & Security › \(listName)" }

    /// What to do once System Settings opens, in order. Every macOS asks first, with a warning of its own.
    var steps: [String] {
        switch self {
        case .accessibility, .deviceControl:
            ["If macOS asks, click Open System Settings.",
             "Turn on Keeptide in Privacy & Security › \(listName). If it’s already on, remove it with − and add it "
                + "again with +.",
             "Quit and reopen Keeptide."]
        case .appProtectionOverride:
            ["If macOS asks, click Open System Settings.",
             "In Privacy & Security › \(listName), click + and choose Keeptide. If Keeptide is already listed, remove "
                + "it with − first.",
             "Click Override System Protections, confirm each item, click Allow System & App Protection Override, "
                + "and enter your password.",
             "Quit and reopen Keeptide."]
        }
    }

    /// What the access is for, against the warnings macOS shows while it is given. The source boundary checks keep
    /// keystroke posting to this file, where only ⌘C and ⌘V are built, and keep the app and its clipboard reader
    /// from reading other apps' interfaces, the screen or keystrokes.
    var reassurance: String {
        let warning = switch self {
        case .accessibility, .deviceControl: "macOS warns that apps with this access can control your Mac."
        case .appProtectionOverride: "macOS lists everything an app with this access could do."
        }
        return warning + " Keeptide uses it only to press ⌘C when you ask to copy a selection into Paste Queue, or "
            + "⌘V after you choose what to paste. It never looks inside other apps or at your screen, and never "
            + "watches what you type."
    }

}

/// Everything direct paste asks of the system. Tests inject a fake or `unavailable`.
@MainActor
struct DirectPasteSystem {
    var setup: DirectPasteSetup
    var frontmostTarget: () -> PasteTarget?
    var canPostEvents: () -> Bool
    var requestPostEventAccess: () -> Bool
    var openAccessibilitySettings: () -> Void
    var isSecureInputEnabled: () -> Bool
    var commandVKeyCode: () -> CGKeyCode?
    var postCommandV: (CGKeyCode) -> Bool
    var postQueueCommandV: (CGKeyCode, pid_t) -> Bool = { _, _ in false }
    var copySelection: (pid_t) -> Bool = { _ in false }

    static var live: DirectPasteSystem {
        DirectPasteSystem(
            setup: .current,
            frontmostTarget: {
                let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
                guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ownProcessIdentifier
                else { return nil }
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                         kCGNullWindowID) as? [[String: Any]] ?? []
                guard let window = PasteTarget.targetWindow(in: windows, frontProcessIdentifier: app.processIdentifier,
                                                            ownProcessIdentifier: ownProcessIdentifier)
                else { return nil }
                return PasteTarget(processIdentifier: app.processIdentifier, bundleIdentifier: app.bundleIdentifier,
                                   name: PasteTarget.name(localizedName: app.localizedName,
                                                          bundleIdentifier: app.bundleIdentifier),
                                   windowNumber: window)
            },
            // Only a current positive preflight result enables either shortcut. Opening Settings or merely requesting
            // access never substitutes for this verification.
            canPostEvents: { CGPreflightPostEventAccess() },
            requestPostEventAccess: { CGRequestPostEventAccess() },
            // The anchor opens Accessibility, Device Control and Data Access, or System & App Protection Override,
            // whichever this macOS has.
            openAccessibilitySettings: {
                guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                else { return }
                NSWorkspace.shared.open(url)
            },
            isSecureInputEnabled: { IsSecureEventInputEnabled() },
            // currentCommandV() calls TIS input-source APIs, which need the main thread; @MainActor guarantees it.
            commandVKeyCode: { ShortcutKeyResolver.currentCommandV().flatMap { CGKeyCode(exactly: $0) } },
            postCommandV: { keyCode in
                guard let keystroke = DirectPasteKeystroke.make(keyCode: keyCode) else { return false }
                withExtendedLifetime(keystroke.source) {
                    keystroke.down.post(tap: .cgSessionEventTap)
                    keystroke.up.post(tap: .cgSessionEventTap)
                }
                return true
            },
            postQueueCommandV: DirectPasteKeystroke.post(keyCode:to:),
            copySelection: { pid in
                guard let key = ShortcutKeyResolver.currentCommandC().flatMap(CGKeyCode.init(exactly:)) else { return false }
                return DirectPasteKeystroke.post(keyCode: key, to: pid)
            })
    }

    static var unavailable: DirectPasteSystem {
        DirectPasteSystem(setup: .current, frontmostTarget: { nil }, canPostEvents: { false },
                          requestPostEventAccess: { false }, openAccessibilitySettings: {},
                          isSecureInputEnabled: { false }, commandVKeyCode: { nil }, postCommandV: { _ in false })
    }
}
