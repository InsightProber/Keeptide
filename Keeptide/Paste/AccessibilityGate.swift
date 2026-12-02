import AppKit
import Carbon

enum DirectPasteKeystroke {
    /// One ⌘V down and up, and the source that holds back local keys while they are posted. Builds, never posts.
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

/// Where System Settings lists the apps that may send keystrokes, named as this Mac shows it. macOS 27 renamed the
/// Accessibility list under Privacy & Security to Device Control and Data Access; the settings link still opens it.
enum DirectPasteSettingsLocation {
    static func path(macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> String {
        let list = macOSMajorVersion >= 27 ? "Device Control and Data Access" : "Accessibility"
        return "System Settings › Privacy & Security › \(list)"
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
            postQueueCommandV: { keyCode, pid in
                guard let keystroke = DirectPasteKeystroke.make(keyCode: keyCode) else { return false }
                withExtendedLifetime(keystroke.source) {
                    keystroke.down.postToPid(pid)
                    keystroke.up.postToPid(pid)
                }
                return true
            })
    }

    static var unavailable: DirectPasteSystem {
        DirectPasteSystem(frontmostTarget: { nil }, canPostEvents: { false }, requestPostEventAccess: { false },
                          openAccessibilitySettings: {}, isSecureInputEnabled: { false }, commandVKeyCode: { nil },
                          postCommandV: { _ in false })
    }
}
