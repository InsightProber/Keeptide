import Foundation
import Observation

/// How the quick access strip is laid out and how it feels, as the Settings window edits them.
/// A change is stored at once, so the next opening of the strip and the next launch both use it.
@MainActor @Observable
final class QuickAccessPreferences {
    static let cardSizeKey = "quickAccess.cardSize"
    /// Where the choice of clips in a row was stored before the cards had sizes. It is only read, and only while no
    /// card size is stored.
    static let clipsPerRowKey = "quickAccessClipsPerRow"
    static let ticksKey = "quickAccessTrackpadTicks"
    static let showsFrequentClipsKey = "quickAccess.showsFrequentClips"
    static let fadesStripEndsKey = "quickAccess.fadesStripEnds"
    static let selectedCardScaleKey = "quickAccess.selectedCardScale"
    static let keepsLineBreaksKey = "textRecognition.keepsLineBreaks"
    static let translationTargetKey = "translation.targetLanguage"
    static let fixedTranslationTargetKey = "translation.fixedTargetLanguage"
    static let translatesAutomaticallyKey = "translation.automatic"
    static let loadsLinkPreviewsKey = "linkPreviews.loads"
    static let extractsTextAutomaticallyKey = "textRecognition.automatic"

    @ObservationIgnored private let defaults: UserDefaults

    var cardSize: CardSize {
        didSet { defaults.set(cardSize.rawValue, forKey: Self.cardSizeKey) }
    }
    /// Whether a Force Touch trackpad ticks as each clip passes.
    var trackpadTicks: Bool {
        didSet { defaults.set(trackpadTicks, forKey: Self.ticksKey) }
    }
    /// Whether the strip opens with the frequent clips at its left. Absent means on.
    var showsFrequentClips: Bool {
        didSet { defaults.set(showsFrequentClips, forKey: Self.showsFrequentClipsKey) }
    }
    /// Whether content continuing beyond the strip's ends fades there. Absent means on.
    var fadesStripEnds: Bool {
        didSet { defaults.set(fadesStripEnds, forKey: Self.fadesStripEndsKey) }
    }
    /// How much larger the strip draws the selected card than the others, from 1.00, as large, to 1.25, as the
    /// Settings slider moves it in steps of 0.01. It is stored kept to that range and to hundredths. Absent means 1.06.
    var selectedCardScale: Double {
        didSet { defaults.set(Self.keptCardScale(selectedCardScale), forKey: Self.selectedCardScaleKey) }
    }

    /// Whether text recognized in an image keeps the image's line breaks, or joins its lines into paragraphs.
    /// Absent means it keeps them.
    var keepsLineBreaks: Bool {
        didSet { defaults.set(keepsLineBreaks, forKey: Self.keepsLineBreaksKey) }
    }

    /// The language last chosen to translate into, by its code, as the language menu names it. Absent means none was
    /// chosen, and translations are made in the first language the person prefers. A language fixed in Settings comes
    /// before it.
    var translationTarget: String? {
        didSet { defaults.set(translationTarget, forKey: Self.translationTargetKey) }
    }

    /// The language Settings fixes translations in, by its code. Absent means Last Used: the one last chosen in the
    /// language menu. Choosing there still keeps that one, for when Settings goes back to Last Used.
    var fixedTranslationTarget: String? {
        didSet { defaults.set(fixedTranslationTarget, forKey: Self.fixedTranslationTargetKey) }
    }

    /// Whether the text in new images is recognized on this Mac as they are copied, as Settings › AI's Extract text
    /// automatically says. Absent means off: text is extracted only when the person asks. Turning it off stops what it
    /// started, through `automaticExtractionTurnedOff`.
    var extractsTextAutomatically: Bool {
        didSet {
            defaults.set(extractsTextAutomatically, forKey: Self.extractsTextAutomaticallyKey)
            if oldValue, !extractsTextAutomatically { automaticExtractionTurnedOff?() }
        }
    }

    /// Called as Extract text automatically is turned off. The app stops what it started.
    @ObservationIgnored var automaticExtractionTurnedOff: (@MainActor () -> Void)?

    /// Whether new text in another language is translated on this Mac as it is copied, as Settings › AI's Translate
    /// automatically says. Absent means off: text is translated only when the person asks.
    var translatesAutomatically: Bool {
        didSet { defaults.set(translatesAutomatically, forKey: Self.translatesAutomaticallyKey) }
    }

    /// Whether link cards show the title and picture of their pages, which Keeptide loads, as Settings › Privacy's Load
    /// link previews says. Absent means on.
    var loadsLinkPreviews: Bool {
        didSet {
            defaults.set(loadsLinkPreviews, forKey: Self.loadsLinkPreviewsKey)
            if loadsLinkPreviews != oldValue { onLoadsLinkPreviewsChange?(loadsLinkPreviews) }
        }
    }

    /// Called as Load link previews is turned on or off. The app removes the previews kept as it is turned off.
    @ObservationIgnored var onLoadsLinkPreviewsChange: ((Bool) -> Void)?

    /// The strip's style as these settings make it, with the enlargement as it is stored. The panel takes it as it
    /// opens.
    var stripStyle: StripStyle {
        StripStyle(selectedScale: CGFloat(Self.keptCardScale(selectedCardScale)), fadesEnds: fadesStripEnds)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        cardSize = Self.storedCardSize(in: defaults)
        // Absent means on; `bool(forKey:)` would read it as off.
        trackpadTicks = defaults.object(forKey: Self.ticksKey) as? Bool ?? true
        showsFrequentClips = defaults.object(forKey: Self.showsFrequentClipsKey) as? Bool ?? true
        selectedCardScale = Self.storedCardScale(in: defaults)
        fadesStripEnds = defaults.object(forKey: Self.fadesStripEndsKey) as? Bool ?? true
        keepsLineBreaks = defaults.object(forKey: Self.keepsLineBreaksKey) as? Bool ?? true
        // Stored values are not trusted: anything but text is no choice, and quick access takes only a code that names
        // a language.
        let target = defaults.object(forKey: Self.translationTargetKey) as? String
        translationTarget = target?.isEmpty == false ? target : nil
        let fixed = defaults.object(forKey: Self.fixedTranslationTargetKey) as? String
        fixedTranslationTarget = fixed?.isEmpty == false ? fixed : nil
        translatesAutomatically = defaults.object(forKey: Self.translatesAutomaticallyKey) as? Bool ?? false
        loadsLinkPreviews = defaults.object(forKey: Self.loadsLinkPreviewsKey) as? Bool ?? true
        extractsTextAutomatically = defaults.object(forKey: Self.extractsTextAutomaticallyKey) as? Bool ?? false
    }

    /// Stored values are not trusted: a number is kept to 1.00–1.25 and to hundredths, and anything else gives the
    /// default. A flag is stored as a number too, and would read as 1 or 0, so it is told apart by its type.
    private static func storedCardScale(in defaults: UserDefaults) -> Double {
        guard let number = defaults.object(forKey: selectedCardScaleKey) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return Double(StripStyle.standard.selectedScale)
        }
        return keptCardScale(number.doubleValue)
    }

    /// `scale` taken to the nearer end of 1.00–1.25 and rounded to hundredths; one that is not finite gives the
    /// default.
    private static func keptCardScale(_ scale: Double) -> Double {
        guard scale.isFinite else { return Double(StripStyle.standard.selectedScale) }
        let range = StripStyle.scaleRange
        return min(max((scale * 100).rounded() / 100, Double(range.lowerBound)), Double(range.upperBound))
    }

    /// Stored values are not trusted: one that is not a card size gives the default. Where none is stored, the
    /// choice of clips in a row stands in for it: 7 in a row gave the largest previews, 11 the smallest, and
    /// anything else, 9 included, is the default.
    private static func storedCardSize(in defaults: UserDefaults) -> CardSize {
        if let stored = defaults.object(forKey: cardSizeKey) {
            return (stored as? String).flatMap(CardSize.init(rawValue:)) ?? .medium
        }
        return switch defaults.integer(forKey: clipsPerRowKey) {
        case 7: .large
        case 11: .small
        default: .medium
        }
    }
}
