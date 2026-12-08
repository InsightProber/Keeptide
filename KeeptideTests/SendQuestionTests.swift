import XCTest
@testable import Keeptide

/// What a person is asked before a clip goes to a cloud model: when, and in which words. The models, counts and prices
/// are synthetic.
final class SendQuestionTests: XCTestCase {
    private let haiku = CatalogModel(provider: .anthropic, id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5",
                                     outputLimit: 8_192)
    private let luna = CatalogModel(provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna", outputLimit: 8_192)

    private func question(_ clip: SentClip = .text(characters: 1_240, suspectsSecret: false),
                          model: CatalogModel? = nil, asking: AskBeforeSending = .firstTimeForEachProvider,
                          answered: Bool = false, estimate: CostEstimate? = nil) -> SendQuestion? {
        SendQuestion(sending: clip, to: model ?? haiku, asking: asking, answered: answered, estimate: estimate)
    }

    /// Text that looks like it holds a key.
    private let key = SentClip.text(characters: 60, suspectsSecret: true)

    /// An estimate of translating `tokens` tokens of text at `price`.
    private func estimate(tokens: Int, price: ModelPrice?) -> CostEstimate {
        let request = ModelRequest(model: "claude-haiku-5-5", modelName: "Claude Haiku 5.5", instructions: "Translate.",
                                   input: .text("Quarterly plan"), maxOutputTokens: 8_192, thinking: nil, effort: nil)
        return CostEstimate(for: request, task: .translate, inputTokens: tokens, counted: true, price: price)
    }

    func testTheFirstTextForAProviderIsAskedAboutWithSendFirst() throws {
        let asked = try XCTUnwrap(question())
        XCTAssertEqual(asked.title, "Send this text to Anthropic?")
        XCTAssertEqual(asked.message,
                       "Keeptide will send the 1,240 characters of this clip directly from your Mac to Anthropic "
                           + "(claude-haiku-5-5), using your API key. Anthropic's API data policy applies.")
        XCTAssertEqual(asked.dontAskAgain, "Don't ask again for text sent to Anthropic")
        XCTAssertEqual(asked.provider, .anthropic)
        XCTAssertEqual(asked.content, .text)
        XCTAssertNil(asked.warning)
        XCTAssertNil(asked.cost)
        XCTAssertTrue(asked.sendIsDefault)
        XCTAssertEqual(question(.text(characters: 1, suspectsSecret: false))?.message
            .hasPrefix("Keeptide will send the 1 character of this clip"), true)
    }

    func testAnImageIsAskedAboutAsAnImage() throws {
        let asked = try XCTUnwrap(question(.image, model: luna))
        XCTAssertEqual(asked.title, "Send this image to OpenAI?")
        XCTAssertEqual(asked.message, "Keeptide will send this image directly from your Mac to OpenAI (gpt-6-luna), "
                           + "using your API key. OpenAI's API data policy applies.")
        XCTAssertEqual(asked.dontAskAgain, "Don't ask again for images sent to OpenAI")
        XCTAssertEqual(asked.provider, .openAI)
        XCTAssertEqual(asked.content, .image)
    }

    func testAClipCountsTheCharactersAPersonSeesAndLooksAtItsText() async {
        let plain = await SentClip.reading("Quarterly plan")
        XCTAssertEqual(plain, .text(characters: 14, suspectsSecret: false))
        // A character is what a person sees as one, however many code points make it.
        let combined = await SentClip.reading("e\u{301}👍🏽")
        XCTAssertEqual(combined, .text(characters: 2, suspectsSecret: false))
        let key = await SentClip.reading("key: " + "sk-" + "ant-api03-" + String(repeating: "q", count: 40))
        XCTAssertTrue(key.suspectsSecret)
        XCTAssertFalse(SentClip.image.suspectsSecret)
    }

    func testOnceAnsweredNothingIsAskedUnlessEveryTimeIsAsked() throws {
        XCTAssertNil(question(answered: true))
        let everyTime = try XCTUnwrap(question(asking: .everyTime, answered: true))
        XCTAssertNil(everyTime.dontAskAgain, "Nothing is kept while every request is asked about")
        XCTAssertNil(question(asking: .everyTime)?.dontAskAgain)
    }

    func testTextThatLooksLikeAKeyIsAskedAboutEveryTimeWithCancelFirst() throws {
        let asked = try XCTUnwrap(question(key, answered: true))
        XCTAssertEqual(asked.warning, "This text looks like it contains a password or key.")
        XCTAssertFalse(asked.sendIsDefault)
        XCTAssertNil(asked.dontAskAgain, "What is answered about a key isn't kept")
        // Nor before the answer about text is kept: what is answered about this text is about it alone.
        let first = try XCTUnwrap(question(key))
        XCTAssertNil(first.dontAskAgain)
        XCTAssertFalse(first.sendIsDefault)
    }

    func testALargeRequestIsAskedAboutWithWhatItIsLikelyToCost() throws {
        // 40,000 tokens in at $1 a million, and as many out as the request lets the model write, 8,192, at $5.
        let large = estimate(tokens: 40_000, price: ModelPrice(input: 1, output: 5))
        XCTAssertTrue(large.showsBeforeSending)
        let asked = try XCTUnwrap(question(answered: true, estimate: large))
        XCTAssertEqual(asked.cost, "Estimated cost: about $0.08.")
        XCTAssertTrue(asked.sendIsDefault)
        XCTAssertNil(asked.dontAskAgain)
        // Without a price, its size.
        let unpriced = estimate(tokens: 40_000, price: nil)
        XCTAssertEqual(question(answered: true, estimate: unpriced)?.cost, "Estimated size: about 40,000 tokens.")
        // A small one says nothing of its cost, and once answered isn't asked about.
        let small = estimate(tokens: 200, price: ModelPrice(input: 1, output: 5))
        XCTAssertFalse(small.showsBeforeSending)
        XCTAssertNil(question(estimate: small)?.cost)
        XCTAssertNil(question(answered: true, estimate: small))
    }

    func testAFirstLargeRequestOffersTheBoxAndSaysWhatItIsLikelyToCost() throws {
        let large = estimate(tokens: 40_000, price: ModelPrice(input: 1, output: 5))

        let asked = try XCTUnwrap(question(estimate: large))

        XCTAssertEqual(asked.cost, "Estimated cost: about $0.08.")
        XCTAssertEqual(asked.dontAskAgain, "Don't ask again for text sent to Anthropic")
        XCTAssertTrue(asked.sendIsDefault)
    }

    func testALargeRequestOfTextLikeAKeySaysBothWithCancelFirst() throws {
        let large = estimate(tokens: 40_000, price: ModelPrice(input: 1, output: 5))

        let asked = try XCTUnwrap(question(key, answered: true, estimate: large))

        XCTAssertEqual(asked.cost, "Estimated cost: about $0.08.")
        XCTAssertEqual(asked.warning, "This text looks like it contains a password or key.")
        XCTAssertFalse(asked.sendIsDefault)
        XCTAssertNil(asked.dontAskAgain)
    }
}
