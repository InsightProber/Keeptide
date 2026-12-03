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
    /// This run of Keeptide may send ⌘V.
    case on
    /// This run asked for access but still cannot send ⌘V: the system lets Keeptide use a grant once it reopens.
    case awaitsReopen
    case off

    init(canPostEvents: Bool, accessRequested: Bool) {
        if canPostEvents {
            self = .on
        } else {
            self = accessRequested ? .awaitsReopen : .off
        }
    }
}

/// Where System Settings lists apps that may send keystrokes, and the least-privilege setup this Mac shows. macOS
/// 27.0–27.2 called the list Device Control and Data Access. From 27.3, non-assistive control belongs under System &
/// App Protection Override, where a person can restrict Keeptide to only the apps they want it to paste into.
enum DirectPasteSettingsLocation {
    static func path(macOSVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        let list: String
        if usesSystemAppProtectionOverride(macOSVersion) {
            list = "System & App Protection Override"
        } else if macOSVersion.majorVersion >= 27 {
            list = "Device Control and Data Access"
        } else {
            list = "Accessibility"
        }
        return "System Settings › Privacy & Security › \(list)"
    }

    static func setupInstructions(
        macOSVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        if usesSystemAppProtectionOverride(macOSVersion) {
            return "In \(path(macOSVersion: macOSVersion)), select Keeptide when macOS asks, choose only the apps "
                + "you want Keeptide to paste into, then quit and reopen Keeptide."
        }
        return "Allow Keeptide in \(path(macOSVersion: macOSVersion)), then quit and reopen Keeptide."
    }

    private static func usesSystemAppProtectionOverride(_ version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
    }
}

/// Everything direct paste asks of the system. Tests inject a fake or `unavailable`.
@MainActor
struct DirectPasteSystem {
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
            // Preflight answers for this process: after the user grants access, posting works at
            // once, but preflight stays false until Keeptide relaunches.
            canPostEvents: { CGPreflightPostEventAccess() },
            requestPostEventAccess: { CGRequestPostEventAccess() },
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
        DirectPasteSystem(frontmostTarget: { nil }, canPostEvents: { false }, requestPostEventAccess: { false },
                          openAccessibilitySettings: {}, isSecureInputEnabled: { false }, commandVKeyCode: { nil },
                          postCommandV: { _ in false })
    }
}
