import XCTest
@testable import Keeptide

/// What a person is asked before a clip goes to a cloud model, from what Settings › AI keeps, and the answers kept. The
/// preferences are a suite of each test's own, the keychain is held in memory, and the keys and text are synthetic.
@MainActor
final class SendConsentTests: XCTestCase {
    private let claudeKey = APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd")
    /// A replacement that ends as the key before it does.
    private let replacementKey = APIKey("sk-ant-api03-replacement-synthetic-key-for-tests-AbCd")
    private let haiku = CatalogModel(provider: .anthropic, id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5",
                                     outputLimit: 8_192)
    private let luna = CatalogModel(provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna", outputLimit: 8_192)
    private let plain = SentClip.text(characters: 14, suspectsSecret: false)

    /// Consent over a suite of preferences of the test's own, with an Anthropic key kept. Every key is kept at the same
    /// moment, as with a clock that stands still.
    private func consent() async throws -> (SendConsent, CloudModelPreferences, ProviderConnections) {
        let suiteName = "SendConsentTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        let moment = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let keys = KeychainCredentialStore(keychain: KeychainStandIn(), now: { moment })
        let connections = ProviderConnections(defaults: defaults, keys: keys, list: ProvidersStandIn().list,
                                              now: { moment })
        _ = try await connections.keep(ProviderListing(key: claudeKey, provider: .anthropic, models: [],
                                                       listed: moment))
        return (SendConsent(preferences: preferences, connections: connections), preferences, connections)
    }

    func testTheAnswerKeptIsAskedNoMoreButAKeyIsAlwaysAskedAbout() async throws {
        let (consent, _, _) = try await consent()
        let first = try XCTUnwrap(consent.question(sending: plain, to: haiku, estimate: nil))
        XCTAssertEqual(first.dontAskAgain, "Don't ask again for text sent to Anthropic")

        XCTAssertTrue(consent.keep(first, askedUnder: try XCTUnwrap(consent.askedUnder(for: .anthropic))))

        XCTAssertNil(consent.question(sending: plain, to: haiku, estimate: nil))
        let key = SentClip.text(characters: 60, suspectsSecret: true)
        XCTAssertEqual(consent.question(sending: key, to: haiku, estimate: nil)?.warning,
                       "This text looks like it contains a password or key.")
        // An image is asked about apart.
        XCTAssertEqual(consent.question(sending: .image, to: haiku, estimate: nil)?.title,
                       "Send this image to Anthropic?")
    }

    func testAQuestionThatOfferedNoBoxKeepsNothing() async throws {
        let (consent, preferences, _) = try await consent()
        let askedUnder = try XCTUnwrap(consent.askedUnder(for: .anthropic))
        let key = try XCTUnwrap(consent.question(sending: .text(characters: 60, suspectsSecret: true), to: haiku,
                                                 estimate: nil))

        XCTAssertFalse(consent.keep(key, askedUnder: askedUnder))

        XCTAssertTrue(preferences.needsAsking(before: .text, to: .anthropic))
    }

    func testAnAnswerKeptForOneProviderIsntOneForAnother() async throws {
        let (consent, _, _) = try await consent()
        let first = try XCTUnwrap(consent.question(sending: plain, to: haiku, estimate: nil))
        consent.keep(first, askedUnder: try XCTUnwrap(consent.askedUnder(for: .anthropic)))

        let asked = try XCTUnwrap(consent.question(sending: plain, to: luna, estimate: nil))

        XCTAssertEqual(asked.title, "Send this text to OpenAI?")
        XCTAssertEqual(asked.dontAskAgain, "Don't ask again for text sent to OpenAI")
    }

    func testAnAnswerGivenAsTheKeyWasRemovedIsntKept() async throws {
        let (consent, preferences, connections) = try await consent()
        let askedUnder = try XCTUnwrap(consent.askedUnder(for: .anthropic))
        let first = try XCTUnwrap(consent.question(sending: plain, to: haiku, estimate: nil))

        try await connections.remove(.anthropic)

        XCTAssertNil(consent.askedUnder(for: .anthropic))
        XCTAssertFalse(consent.keep(first, askedUnder: askedUnder))
        XCTAssertTrue(preferences.needsAsking(before: .text, to: .anthropic))
    }

    func testAnAnswerGivenUnderAKeySinceReplacedIsntKeptHoweverAlikeTheyAre() async throws {
        let (consent, preferences, connections) = try await consent()
        let askedUnder = try XCTUnwrap(consent.askedUnder(for: .anthropic))
        let first = try XCTUnwrap(consent.question(sending: plain, to: haiku, estimate: nil))

        // The replacement keeps the keychain item, ends as the key before it did, and is kept at the same moment: all
        // that is kept of it is as it was.
        _ = try await connections.keep(ProviderListing(key: replacementKey, provider: .anthropic, models: [],
                                                       listed: Date(timeIntervalSinceReferenceDate: 800_000_000)))
        XCTAssertEqual(connections.credentials[.anthropic], askedUnder.credential)

        XCTAssertFalse(consent.keep(first, askedUnder: askedUnder))
        XCTAssertTrue(preferences.needsAsking(before: .text, to: .anthropic))
        // Asked again under the new key, the answer is kept.
        XCTAssertTrue(consent.keep(first, askedUnder: try XCTUnwrap(consent.askedUnder(for: .anthropic))))
        XCTAssertFalse(preferences.needsAsking(before: .text, to: .anthropic))
    }

    func testWhileEveryRequestIsAskedAboutNothingIsKept() async throws {
        let (consent, preferences, _) = try await consent()
        let askedUnder = try XCTUnwrap(consent.askedUnder(for: .anthropic))
        let first = try XCTUnwrap(consent.question(sending: plain, to: haiku, estimate: nil))

        preferences.askBeforeSending = .everyTime

        XCTAssertNil(try XCTUnwrap(consent.question(sending: plain, to: haiku, estimate: nil)).dontAskAgain)
        // Nor is an answer to a question asked before Settings changed.
        XCTAssertFalse(consent.keep(first, askedUnder: askedUnder))
        preferences.askBeforeSending = .firstTimeForEachProvider
        XCTAssertTrue(preferences.needsAsking(before: .text, to: .anthropic))
    }
}
