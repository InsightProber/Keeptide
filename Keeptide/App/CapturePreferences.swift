import Foundation
import Observation

/// What Keeptide skips of what is copied: the apps whose copies it never keeps. It keeps every other new copy whenever
/// it runs, and has no switch for that.
@MainActor @Observable
final class CapturePreferences {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var onChange: (() -> Void)?

    var excludedApplications: [String] {
        didSet {
            guard oldValue != excludedApplications else { return }
            defaults.set(excludedApplications, forKey: "captureExcludedApplications")
            onChange?()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        excludedApplications = Array(Set((defaults.stringArray(forKey: "captureExcludedApplications") ?? []).map(Self.normalized))).sorted()
    }

    func addExclusion(_ bundleIdentifier: String) {
        let value = Self.normalized(bundleIdentifier)
        guard !value.isEmpty, !value.utf8.contains(0), !excludedApplications.contains(value) else { return }
        excludedApplications = (excludedApplications + [value]).sorted()
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func removeExclusion(_ bundleIdentifier: String) {
        excludedApplications.removeAll { $0 == Self.normalized(bundleIdentifier) }
    }

    static let textLinksSinceKey = "links.textLinksSince"

    /// When text that is one web address began to count as a link here: the first launch that asked, kept from then
    /// on. A text link copied before it stays text, so that no page is loaded for what the history already held.
    func textLinksSince(now: Date = Date()) -> Date {
        if let since = defaults.object(forKey: Self.textLinksSinceKey) as? Date { return since }
        defaults.set(now, forKey: Self.textLinksSinceKey)
        return now
    }
}
