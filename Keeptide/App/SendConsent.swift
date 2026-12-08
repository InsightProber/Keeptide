import Foundation

/// What a person is asked before a clip goes to a cloud model, from the answers Settings › AI keeps, and the answers
/// they give, kept only while the provider's key is as it was when they were asked.
@MainActor
struct SendConsent {
    /// What a question is asked under: the provider's key, and how many changes to it had begun. An answer is kept only
    /// while both are as they were, so that one given after the key began to be replaced or removed isn't, whatever the
    /// replacement has in common with the key before it.
    struct AskedUnder: Equatable, Sendable {
        let credential: Credential
        let changes: Int
    }

    let preferences: CloudModelPreferences
    let connections: ProviderConnections

    /// What is asked before `clip` goes to `model`, or nil to send it without asking.
    func question(sending clip: SentClip, to model: CatalogModel, estimate: CostEstimate?) -> SendQuestion? {
        let asking = preferences.askBeforeSending
        let answered = asking == .firstTimeForEachProvider
            && !preferences.needsAsking(before: clip.content, to: model.provider)
        return SendQuestion(sending: clip, to: model, asking: asking, answered: answered, estimate: estimate)
    }

    /// What a question about sending to `provider` is asked under now; nil while it has no key, when nothing can be
    /// sent to it. A question is put away once this is no longer what it was asked under.
    func askedUnder(for provider: ProviderPreset.ID) -> AskedUnder? {
        connections.credentials[provider].map {
            AskedUnder(credential: $0, changes: connections.changesBegun(to: provider))
        }
    }

    /// Keeps the "Don't ask again" a person left checked in `question`, while its provider's key is as it was when
    /// they were asked, `askedUnder`, and Settings › AI still asks only the first time. A question that offered no box
    /// keeps nothing. Returns whether the answer was kept.
    @discardableResult
    func keep(_ question: SendQuestion, askedUnder: AskedUnder) -> Bool {
        guard question.dontAskAgain != nil, preferences.askBeforeSending == .firstTimeForEachProvider,
              self.askedUnder(for: question.provider) == askedUnder else { return false }
        preferences.remember(question.content, to: question.provider)
        return true
    }
}
