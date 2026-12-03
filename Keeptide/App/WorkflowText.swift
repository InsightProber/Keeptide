import Foundation

/// Copy used by the snippet, prompt and paste queue surfaces.
enum WorkflowText {
    private static let chinese = Bundle.preferredLocalizations(
        from: ["en", "zh-Hans"], forPreferences: Locale.preferredLanguages
    ).first == "zh-Hans"

    static func value(_ english: String, _ simplifiedChinese: String) -> String {
        chinese ? simplifiedChinese : english
    }

    /// A locale matching the copy chosen above, for dates and counts embedded in that copy.
    static var locale: Locale { Locale(identifier: chinese ? "zh-Hans" : "en") }
}
