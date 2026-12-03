import Carbon
import Foundation
import Observation

enum QuickAccessShortcut: String, CaseIterable, Codable, Sendable {
    case commandShiftV
    case commandOptionV
    case commandControlV
    case disabled

    var displayName: String {
        switch self {
        case .commandShiftV: "⇧⌘V"
        case .commandOptionV: "⌥⌘V"
        case .commandControlV: "⌃⌘V"
        case .disabled: "Off"
        }
    }

    var copyToQueueDisplayName: String {
        displayName.replacingOccurrences(of: "V", with: "C")
    }

    var carbonModifiers: UInt32? {
        switch self {
        case .commandShiftV: UInt32(cmdKey | shiftKey)
        case .commandOptionV: UInt32(cmdKey | optionKey)
        case .commandControlV: UInt32(cmdKey | controlKey)
        case .disabled: nil
        }
    }
}

@MainActor @Observable
final class GlobalShortcutPreferences {
    static let selectionKey = "quickAccess.globalShortcut"
    static let queueCopyKey = "pasteQueue.copyShortcut"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    private(set) var selection: QuickAccessShortcut

    init(defaults: UserDefaults = .standard, key: String = GlobalShortcutPreferences.selectionKey) {
        self.defaults = defaults
        self.key = key
        selection = defaults.string(forKey: key)
            .flatMap(QuickAccessShortcut.init(rawValue:)) ?? .commandShiftV
    }

    func store(_ selection: QuickAccessShortcut) {
        self.selection = selection
        defaults.set(selection.rawValue, forKey: key)
    }
}
