import Foundation

/// Copy used by the snippet, prompt and paste queue surfaces.
enum WorkflowText {
    // Use the language macOS selected from the localizations shipped by this app.
    private static let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"

    static func value(_ english: String, _ simplifiedChinese: String) -> String {
        chinese ? simplifiedChinese : english
    }

    /// A locale matching the copy chosen above, for dates and counts embedded in that copy.
    static var locale: Locale { Locale(identifier: chinese ? "zh-Hans" : "en") }
}
