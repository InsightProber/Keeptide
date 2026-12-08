import Foundation

/// A clip as it would go to a cloud model, as the question before it needs it: text, with how many characters it has
/// and whether it looks like it holds a credential, or an image, which is sent with no text to look at.
enum SentClip: Equatable, Sendable {
    case text(characters: Int, suspectsSecret: Bool)
    case image

    /// `text` as it is sent. Counting its characters and reading it for a credential take time in proportion to its
    /// length, so they are done away from the main thread.
    @concurrent static func reading(_ text: String) async -> SentClip {
        .text(characters: text.count, suspectsSecret: SuspectedSecret.isLikely(in: text))
    }

    var content: SentContent {
        switch self {
        case .text: .text
        case .image: .image
        }
    }

    var suspectsSecret: Bool {
        if case .text(_, let suspectsSecret) = self { return suspectsSecret }
        return false
    }
}

/// What a person is asked before a clip goes to a cloud model, answered in the result column. They are asked the first
/// time each kind of content goes to each provider, or every time, as Settings › AI says; every time for text that
/// looks like it holds a credential, such as an API key or a password written into a link; and for a request large
/// enough that what it is likely to cost is worth saying first.
struct SendQuestion: Equatable, Sendable {
    /// Where the clip would go, and what kind of content it is: what "Don't ask again" keeps an answer for.
    let provider: ProviderPreset.ID
    let content: SentContent
    let title: String
    let message: String
    /// What sending is likely to cost, when that is worth saying first.
    let cost: String?
    /// Why the text is asked about whatever was answered before.
    let warning: String?
    /// The box that keeps the answer for this provider and kind of content, checked at first. Nil when there is nothing
    /// to keep: while every request is asked about, once the answer is kept, or for text that looks like it holds a
    /// credential, whose answer is about that text alone.
    let dontAskAgain: String?
    /// Whether Send is the default button; for text that looks like it holds a credential, Don't Send is.
    let sendIsDefault: Bool

    /// What is asked before `clip` goes to `model`; nil when nothing is. `asking` is how often Settings says to ask,
    /// `answered` whether the answer for this provider and kind of content is kept, and `estimate` what the request is
    /// likely to cost.
    init?(sending clip: SentClip, to model: CatalogModel, asking: AskBeforeSending, answered: Bool,
          estimate: CostEstimate?) {
        let isLarge = estimate?.showsBeforeSending == true
        let asksFirstTime = asking == .firstTimeForEachProvider && !answered
        guard asking == .everyTime || asksFirstTime || clip.suspectsSecret || isLarge else { return nil }
        provider = model.provider
        content = clip.content
        let name = model.provider.displayName
        let directly = "directly from your Mac to \(name) (\(model.id)), using your API key. "
            + "\(name)'s API data policy applies."
        switch clip {
        case .text(let characters, _):
            let count = characters.formatted(.number.locale(Locale(identifier: "en_US")))
            title = "Send this text to \(name)?"
            message = "Keeptide will send the \(count) \(characters == 1 ? "character" : "characters") of this clip "
                + directly
        case .image:
            title = "Send this image to \(name)?"
            message = "Keeptide will send this image " + directly
        }
        cost = isLarge ? estimate.map(Self.cost) : nil
        warning = clip.suspectsSecret ? "This text looks like it contains a password or key." : nil
        dontAskAgain = asksFirstTime && !clip.suspectsSecret
            ? "Don't ask again for \(clip.content == .text ? "text" : "images") sent to \(name)" : nil
        sendIsDefault = !clip.suspectsSecret
    }

    /// What a request is likely to cost, or without a price, how large it is.
    private static func cost(_ estimate: CostEstimate) -> String {
        if let dollars = estimate.dollars { return "Estimated cost: " + CostEstimate.describe(dollars) + "." }
        return "Estimated size: about "
            + estimate.inputTokens.formatted(.number.locale(Locale(identifier: "en_US"))) + " tokens."
    }
}
