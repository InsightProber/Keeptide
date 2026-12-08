import CoreGraphics
import ImageIO
import XCTest
@testable import Keeptide

/// A cloud model as the engine for the text in an image and for translation: what it sends, with the person's prompts
/// and key, and what it reports. A stand-in answers in place of the network; the key, text and images are synthetic.
@MainActor
final class CloudEngineTests: XCTestCase {
    private static let stream = ["Content-Type": "text/event-stream"]
    private let english = Locale.Language(identifier: "en")
    private let french = Locale.Language(identifier: "fr")
    private let chinese = Locale.Language(identifier: "zh-Hans")
    nonisolated private static let claudeKey = APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd")
    nonisolated private static let openAIKey = APIKey("sk-proj-synthetic-key-for-tests-only-0123-WxYz")
    private let haiku = CatalogModel(provider: .anthropic, id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5",
                                     readsImages: true, thinking: .disabled, effort: .low, outputLimit: 8_192)
    private let prompts = CloudPrompts(textRecognition: "Read every word, in {preferred_languages}.",
                                       translation: "Make {source_language} into {target_language}.")
    /// A price for the model, in dollars per million tokens, made up for the tests.
    private let price = ModelPrice(input: 1, output: 5)
    private var priced: CatalogModel {
        var model = haiku
        model.price = price
        return model
    }

    override func setUp() async throws {
        StubService.reset()
    }

    override func tearDown() async throws {
        StubService.reset()
    }

    func testTheTextInAnImageIsAskedForWithThePersonsPromptAndTheImageRedrawn() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Quarterly plan")]))

        let result = await collect(engine().recognizeText(in: { Self.image(width: 300, height: 200) },
                                                          keepingLineBreaks: true))

        XCTAssertNil(result.error)
        XCTAssertTrue(result.events.contains { event in
            if case .started(let info) = event { return info.engine == "Claude Haiku 5.5" } else { return false }
        })
        XCTAssertTrue(result.events.contains(.delta("Quarterly plan")))
        XCTAssertEqual(result.events.last, .finished(.completed))
        let seen = try XCTUnwrap(StubService.requests.first)
        XCTAssertEqual(StubService.requests.count, 1)
        XCTAssertEqual(seen.request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(seen.request.value(forHTTPHeaderField: "x-api-key"), Self.claudeKey.value)
        let body = try Self.json(seen.body)
        XCTAssertEqual(body["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(body["max_tokens"] as? Int, 8_192, "The model's own limit")
        XCTAssertEqual((body["thinking"] as? [String: Any])?["type"] as? String, "disabled")
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "low")
        let languages = PromptLanguages(source: nil, target: english, preferred: [english, chinese])
        XCTAssertEqual(body["system"] as? String,
                       PromptTask.textRecognition.instructions(from: prompts.textRecognition, languages: languages))
        let image = try XCTUnwrap(Self.content(of: body)?["source"] as? [String: Any])
        XCTAssertEqual(image["media_type"] as? String, "image/png")
        let png = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(image["data"] as? String)))
        XCTAssertEqual(Self.decodedSize(png), [300, 200])
    }

    func testATextIsTranslatedWithThePersonsPromptFilledForItsLanguages() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan trimestriel")]))

        let result = await collect(engine().translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertNil(result.error)
        XCTAssertTrue(result.events.contains(.delta("Plan trimestriel")))
        let body = try Self.json(StubService.requests.first?.body)
        let languages = PromptLanguages(source: english, target: french, preferred: [english, chinese])
        XCTAssertEqual(body["system"] as? String,
                       PromptTask.translation.instructions(from: prompts.translation, languages: languages))
        XCTAssertTrue((body["system"] as? String)?.hasPrefix("Make English into French.") == true)
        XCTAssertEqual(Self.content(of: body)?["type"] as? String, "text")
        XCTAssertEqual(Self.content(of: body)?["text"] as? String, "Quarterly plan")
    }

    func testAnImageIsReadAndTranslatedInOneRequest() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan")]))

        _ = await collect(engine().translateImage({ Self.image(width: 120, height: 80) }, to: french,
                                                  keepingLineBreaks: true))

        let body = try Self.json(StubService.requests.first?.body)
        let languages = PromptLanguages(source: nil, target: french, preferred: [english, chinese])
        XCTAssertEqual(body["system"] as? String,
                       PromptTask.imageTranslationInstructions(recognition: prompts.textRecognition,
                                                               translation: prompts.translation,
                                                               languages: languages))
        XCTAssertEqual(Self.content(of: body)?["type"] as? String, "image")
    }

    func testAnOpenAIModelsRequestGoesToOpenAI() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Data()]))
        let luna = CatalogModel(provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna", readsImages: true,
                                effort: .low, outputLimit: 16_384)

        _ = await collect(engine(luna, key: { Self.openAIKey }).translate({ "Quarterly plan" }, from: english, to: french))

        let seen = try XCTUnwrap(StubService.requests.first)
        XCTAssertEqual(seen.request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(seen.request.value(forHTTPHeaderField: "Authorization"), "Bearer \(Self.openAIKey.value)")
        XCTAssertEqual(try Self.json(seen.body)["model"] as? String, "gpt-6-luna")
    }

    func testWithoutItsKeyNothingIsSentAndTheColumnCanSayWhy() async {
        let missing = engine(key: { throw CredentialError.missing(.anthropic) })

        let result = await collect(missing.translate({ "Quarterly plan" }, from: nil, to: french))

        let error = result.error as? GenerationError
        XCTAssertEqual(error?.kind, .keyUnavailable)
        XCTAssertEqual(error?.message, CredentialError.missing(.anthropic).message)
        XCTAssertTrue(StubService.requests.isEmpty)
    }

    func testAnotherProvidersKeyIsNeverSent() async {
        let result = await collect(engine(key: { Self.openAIKey }).translate({ "Quarterly plan" }, from: nil, to: french))

        let error = result.error as? GenerationError
        XCTAssertEqual(error?.kind, .keyUnavailable)
        XCTAssertEqual(error?.message,
                       "The key kept for Anthropic isn't one of its API keys. Replace it in Settings › AI.")
        XCTAssertTrue(StubService.requests.isEmpty)
    }

    func testNothingIsReadUntilTheRequestIsMadeAndThenTheKeyBeforeTheClip() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan")]))
        let calls = Calls()
        let source = engine(key: { calls.note("key"); return Self.claudeKey })
            .translate({ calls.note("text"); return "Quarterly plan" }, from: english, to: french)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(calls.all, [], "Made, but not read")

        _ = await collect(source)
        XCTAssertEqual(calls.all, ["key", "text"])

        // Without its key, the clip isn't read.
        let without = Calls()
        _ = await collect(engine(key: { without.note("key"); throw CredentialError.missing(.anthropic) })
            .translate({ without.note("text"); return "Quarterly plan" }, from: nil, to: french))
        XCTAssertEqual(without.all, ["key"])
    }

    func testStoppedWhileItsKeyIsReadNothingMoreIsDone() async throws {
        let calls = Calls()
        // A keychain read that can't be stopped, as when the keychain asks the person.
        let keychain = Gate()
        let source = engine(key: {
            calls.note("key")
            await keychain.wait()
            return Self.claudeKey
        }).translate({ calls.note("text"); return "Quarterly plan" }, from: english, to: french)
        let reading = Task { await collect(source) }
        try await eventually { calls.all == ["key"] }

        reading.cancel()
        _ = await reading.value
        await keychain.open()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(calls.all, ["key"], "The clip isn't read once stopped")
        XCTAssertTrue(StubService.requests.isEmpty)
    }

    func testAnImageForAModelThatReadsNoneEndsBeforeAnythingIsRead() async {
        let sonnet = CatalogModel(provider: .anthropic, id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5",
                                  readsImages: false, outputLimit: 8_192)
        let calls = Calls()

        let result = await collect(engine(sonnet, key: { calls.note("key"); return Self.claudeKey })
            .recognizeText(in: { calls.note("image"); return Self.image(width: 10, height: 10) },
                           keepingLineBreaks: true))

        XCTAssertEqual((result.error as? GenerationError)?.kind, .modelUnavailable)
        XCTAssertEqual((result.error as? GenerationError)?.message,
                       "Claude Sonnet 5.5 doesn't read images. Choose another model.")
        XCTAssertEqual(calls.all, [])
        XCTAssertTrue(StubService.requests.isEmpty)
    }

    func testTheTextInAnImageIsAskedForAsParagraphsWhenItsLineBreaksArentKept() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan")]))

        _ = await collect(engine().recognizeText(in: { Self.image(width: 40, height: 30) }, keepingLineBreaks: false))
        _ = await collect(engine().recognizeText(in: { Self.image(width: 40, height: 30) }, keepingLineBreaks: true))
        _ = await collect(engine().translateImage({ Self.image(width: 40, height: 30) }, to: french,
                                                  keepingLineBreaks: false))

        let systems = try StubService.requests.map { try Self.json($0.body)["system"] as? String ?? "" }
        XCTAssertEqual(systems.count, 3)
        XCTAssertTrue(systems[0].hasSuffix("\n\n" + CloudRequests.joiningLines))
        XCTAssertFalse(systems[1].contains(CloudRequests.joiningLines))
        XCTAssertTrue(systems[2].hasSuffix("\n\n" + CloudRequests.joiningLines))
    }

    func testWhatCantBeReadEndsTheRequestBeforeAnythingIsSentAsTheColumnSaysIt() async {
        let gone = await collect(engine().recognizeText(in: { throw StoreError.notFound }, keepingLineBreaks: true))
        XCTAssertEqual(gone.error as? GenerationError, .contentUnavailable)
        XCTAssertTrue(StubService.requests.isEmpty)

        struct Odd: Error {}
        XCTAssertEqual(CloudEngine.failure(for: Odd()) as? GenerationError,
                       GenerationError(kind: .contentUnavailable, message: "This item couldn't be read."))
        XCTAssertEqual(CloudEngine.failure(for: SentImage.Failure.notEncoded) as? GenerationError,
                       GenerationError(kind: .contentUnavailable, message: "This image couldn't be read."))
        XCTAssertEqual(CloudEngine.failure(for: SentImage.Failure.wouldBeUnreadable) as? GenerationError,
                       GenerationError(kind: .imageTooLongForCloud,
                                       message: "This image is too long for a cloud model to read its text. Use this "
                                           + "Mac instead."))
        let goneOrChanged: [any Error] = [StoreError.staleReference, PasteRefusal.contentUnavailable,
                                          PasteboardWriterError.nonActionableContent,
                                          PasteboardWriterError.invalidRepresentationBytes(itemIndex: 0,
                                                                                           representationIndex: 0)]
        for gone in goneOrChanged {
            XCTAssertEqual(CloudEngine.failure(for: gone) as? GenerationError, .contentUnavailable, "\(gone)")
        }
        let unreadableImages: [any Error] = [PreviewLoadError.couldNotDecodeImage, PreviewLoadError.invalidImageDimensions]
        for unreadable in unreadableImages {
            XCTAssertEqual(CloudEngine.failure(for: unreadable) as? GenerationError,
                           GenerationError(kind: .contentUnavailable, message: "This image couldn't be read."),
                           "\(unreadable)")
        }
        XCTAssertEqual(CloudEngine.failure(for: PreviewLoadError.originalImageTooLarge) as? GenerationError,
                       GenerationError(kind: .imageTooLarge, message: "This image is too large to send."))
        XCTAssertTrue(CloudEngine.failure(for: CancellationError()) is CancellationError, "A stop stays a stop")
        let overloaded = GenerationError(kind: .overloaded, message: "Claude is busy right now. Try again.")
        XCTAssertEqual(CloudEngine.failure(for: overloaded) as? GenerationError, overloaded)
    }

    func testStoppingTheJobStopsItsRequest() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.opening("Plan"), Self.closing],
                                    holdsAfterFirst: true, releasesOnItsOwn: false))
        let source = engine().translate({ "Quarterly plan" }, from: english, to: french)
        let reading = Task { await collect(source) }
        try await eventually { StubService.requests.count == 1 }

        reading.cancel()
        _ = await reading.value

        try await eventually { StubService.cancellations == 1 }
    }

    func testWhatATranslationIsLikelyToCostIsCountedFromTheRequestItWouldSend() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan trimestriel")]))
        let estimate = try XCTUnwrap(engine(priced).estimate(translating: "Quarterly plan", from: english,
                                                             into: french))

        _ = await collect(engine(priced).translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertFalse(estimate.counted, "Counted roughly, on this Mac")
        // As the request sent: the person's prompt, filled in, and the text.
        let body = try Self.json(StubService.requests.first?.body)
        let system = try XCTUnwrap(body["system"] as? String)
        let text = try XCTUnwrap(Self.content(of: body)?["text"] as? String)
        XCTAssertEqual(estimate.inputTokens, TokenEstimate.rough(system) + TokenEstimate.rough(text))
        XCTAssertNotNil(estimate.dollars)
        let unpriced = engine().estimate(translating: "Quarterly plan", from: english, into: french)
        XCTAssertNil(unpriced?.dollars, "Without a price, no cost")
    }

    func testEachRequestSentIsTheOneItsRequestsMake() async throws {
        // Settings › AI's example request shows what `requests` makes: what is sent must be exactly that, for each
        // task.
        let engine = engine()
        let picture = Self.image(width: 120, height: 80)
        let redrawn = try SentImage(picture)
        let image = ModelRequest.Input.image(redrawn.data, mediaType: redrawn.mediaType)
        let cases: [(name: String, sent: any GenerationSource, made: ModelRequest)] = [
            ("translation", engine.translate({ "Quarterly plan" }, from: english, to: french),
             engine.requests.translation(of: "Quarterly plan", from: english, to: french)),
            ("the text in an image, as paragraphs", engine.recognizeText(in: { picture }, keepingLineBreaks: false),
             engine.requests.textRecognition(of: image, keepingLineBreaks: false)),
            ("an image read and translated", engine.translateImage({ picture }, to: french, keepingLineBreaks: true),
             engine.requests.imageTranslation(of: image, to: french, keepingLineBreaks: true)),
        ]
        for (name, sent, made) in cases {
            StubService.reset()
            StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan")]))

            _ = await collect(sent)
            _ = await collect(AnthropicMessagesSource(client: ModelClient(protocolClasses: [StubService.self]),
                                                      key: Self.claudeKey, request: made))

            XCTAssertEqual(StubService.requests.count, 2, name)
            let sentBody = try Self.json(StubService.requests.first?.body) as NSDictionary
            let madeBody = try Self.json(StubService.requests.last?.body) as NSDictionary
            XCTAssertEqual(sentBody, madeBody, name)
        }
    }

    func testOnlyAModelKnownToReadImagesSaysItReadsThem() {
        XCTAssertTrue(engine().readsImages)
        var unknown = haiku
        unknown.readsImages = nil
        XCTAssertFalse(engine(unknown).readsImages, "Before its provider says")
        var none = haiku
        none.readsImages = false
        XCTAssertFalse(engine(none).readsImages)
    }

    func testItIsACloudEngineThatNeedsNothingDownloaded() async {
        let engine = engine()
        XCTAssertEqual(engine.tier, .cloud)
        let languages = await engine.supportedLanguages()
        XCTAssertEqual(languages, [french, chinese])
        let status = await engine.status(of: TranslationPair(source: english, target: french))
        XCTAssertEqual(status, .installed)
    }

    // MARK: The month's usage

    func testARequestAnsweredIsCountedOnceAtTheCatalogsPrice() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan trimestriel")]))
        let counted = Counted()

        _ = await collect(engine(priced, counted: counted).translate({ "Quarterly plan" }, from: english, to: french))

        // The answer used 5 tokens of input and 2 of output (`start`, `messageDelta`).
        XCTAssertEqual(counted.costs, [price.cost(input: 5, output: 2)])
    }

    func testARequestNotAnsweredIsntCounted() async {
        // Its key can't be had, so nothing is sent; or its provider turns it away before answering.
        let counted = Counted()
        _ = await collect(engine(priced, counted: counted, key: { throw CredentialError.missing(.anthropic) })
            .translate({ "Quarterly plan" }, from: english, to: french))
        StubService.answer(.respond(status: 429, headers: ["Content-Type": "application/json"], chunks: [
            Data(#"{"type":"error","error":{"type":"rate_limit_error","message":"Rate limited"}}"#.utf8),
        ]))
        let (_, error) = await collect(engine(priced, counted: counted)
            .translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertEqual((error as? GenerationError)?.kind, .rateLimited)
        XCTAssertEqual(counted.costs, [])
    }

    func testARequestStoppedPartWayIsCountedWithoutACost() async throws {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.opening("Plan"), Self.closing],
                                    holdsAfterFirst: true, releasesOnItsOwn: false))
        let counted = Counted()
        let seen = Seen()
        let source = engine(priced, counted: counted).translate({ "Quarterly plan" }, from: english, to: french)
        let reading = Task {
            for try await event in source.events() { seen.note(event) }
        }
        try await eventually { seen.events.contains(.delta("Plan")) }

        reading.cancel()
        _ = await reading.result

        // How much the whole answer used was never said, so what it cost isn't known.
        try await eventually { counted.costs.count == 1 }
        XCTAssertEqual(counted.costs, [nil])
    }

    func testARequestCutOffPartWayIsCountedWithoutACost() async {
        // Its provider said how much it had used when the answer began, but the answer never came to its end, so how
        // much it wrote, and what it cost, aren't known.
        StubService.answer(.fail(.networkConnectionLost, afterChunks: [Self.opening("Plan")]))
        let counted = Counted()

        let (events, error) = await collect(engine(priced, counted: counted)
            .translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertNotNil(error)
        XCTAssertTrue(events.contains { if case .usage = $0 { true } else { false } }, "\(events)")
        XCTAssertEqual(counted.costs, [nil])
    }

    func testAnOpenAIAnswerIsCountedAtTheCatalogsPrice() async {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.sse([
            ("response.created", Self.openAICreated),
            ("response.output_text.delta", Self.openAIText("Plan trimestriel")),
            ("response.completed", Self.openAIEnded("response.completed", "completed")),
        ])]))
        let counted = Counted()

        _ = await collect(engine(pricedLuna, counted: counted, key: { Self.openAIKey })
            .translate({ "Quarterly plan" }, from: english, to: french))

        // The answer used 5 tokens of input and 2 of output (`openAIEnded`).
        XCTAssertEqual(counted.costs, [price.cost(input: 5, output: 2)])
    }

    func testARequestDeclinedAtOnceIsntCounted() async {
        // OpenAI turns a request away by its policies before answering it, as an HTTP error or at the start of its
        // stream; it says nothing it used.
        let counted = Counted()
        let declined = #"{"error":{"message":"B","type":"invalid_request_error","param":null,"code":"bio_policy"}}"#
        StubService.answer([
            .respond(status: 400, headers: ["Content-Type": "application/json"], chunks: [Data(declined.utf8)]),
            .respond(status: 200, headers: Self.stream, chunks: [Self.sse([
                ("response.created", Self.openAICreated),
                ("error", #"{"type":"error","code":"bio_policy","message":"Blocked"}"#),
            ])]),
        ])

        for _ in 0..<2 {
            let (events, _) = await collect(engine(pricedLuna, counted: counted, key: { Self.openAIKey })
                .translate({ "Quarterly plan" }, from: english, to: french))
            XCTAssertEqual(events.last, .finished(.refused))
        }

        XCTAssertEqual(StubService.requests.count, 2)
        XCTAssertEqual(counted.costs, [])
    }

    func testARefusalAfterTextIsCountedWithoutACost() async {
        // The model began to answer before it declined, without saying what it used.
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.sse([
            ("response.created", Self.openAICreated),
            ("response.output_text.delta", Self.openAIText("Plan")),
            ("error", #"{"type":"error","code":"bio_policy","message":"Blocked"}"#),
        ])]))
        let counted = Counted()

        let (events, _) = await collect(engine(pricedLuna, counted: counted, key: { Self.openAIKey })
            .translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertEqual(events.last, .finished(.refused))
        XCTAssertEqual(counted.costs, [nil])
    }

    func testAWholeAnswerThatDoesntSayWhatItUsedIsCountedWithoutACost() async {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.sse([
            ("response.created", Self.openAICreated),
            ("response.completed", #"{"type":"response.completed","response":{"id":"resp_1","status":"completed","#
                + #""usage":null}}"#),
        ])]))
        let counted = Counted()

        let (events, _) = await collect(engine(pricedLuna, counted: counted, key: { Self.openAIKey })
            .translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertEqual(events.last, .finished(.completed))
        XCTAssertEqual(counted.costs, [nil])
    }

    func testARefusalAfterItsProviderSaidWhatItUsedIsCounted() async {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.sse([
            ("response.created", Self.openAICreated),
            ("response.failed", Self.openAIEnded("response.failed", "failed",
                                                 extra: #""error":{"code":"bio_policy","message":"Blocked"},"#)),
        ])]))
        let counted = Counted()

        let (events, _) = await collect(engine(pricedLuna, counted: counted, key: { Self.openAIKey })
            .translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertEqual(events.last, .finished(.refused))
        XCTAssertEqual(counted.costs, [price.cost(input: 5, output: 2)])
    }

    func testARequestToAModelWithoutAPriceIsCountedWithoutACost() async {
        StubService.answer(.respond(status: 200, headers: Self.stream, chunks: [Self.whole("Plan")]))
        let counted = Counted()

        _ = await collect(engine(counted: counted).translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertEqual(counted.costs, [nil])
    }

    // MARK: Helpers

    private func engine(_ model: CatalogModel? = nil, counted: Counted = Counted(),
                        key: @escaping @Sendable () async throws -> APIKey = { CloudEngineTests.claudeKey })
        -> CloudEngine {
        CloudEngine(model: model ?? haiku, prompts: prompts, preferredLanguages: [english, chinese], key: key,
                    client: ModelClient(protocolClasses: [StubService.self]),
                    languages: { [Locale.Language(identifier: "fr"), Locale.Language(identifier: "zh-Hans")] },
                    countRequest: counted.note)
    }

    private var pricedLuna: CatalogModel {
        var model = CatalogModel(provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna", readsImages: true,
                                 effort: .low, outputLimit: 16_384)
        model.price = price
        return model
    }

    private static let openAICreated = #"{"type":"response.created","sequence_number":0,"response":{"id":"resp_1","#
        + #""object":"response","status":"in_progress","model":"gpt-6-luna","output":[],"usage":null}}"#

    private static func openAIText(_ text: String) -> String {
        #"{"type":"response.output_text.delta","sequence_number":5,"item_id":"msg_1","output_index":0,"#
            + #""content_index":0,"delta":"\#(text)"}"#
    }

    /// An OpenAI response's last event, of `type`, with the response's `status`, 5 tokens of input and 2 of output, and
    /// `extra` fields.
    private static func openAIEnded(_ type: String, _ status: String, extra: String = "") -> String {
        #"{"type":"\#(type)","sequence_number":9,"response":{"id":"resp_1","status":"\#(status)",\#(extra)"#
            + #""usage":{"input_tokens":5,"output_tokens":2,"total_tokens":7}}}"#
    }

    private func collect(_ source: any GenerationSource) async -> (events: [GenerationEvent], error: (any Error)?) {
        var events: [GenerationEvent] = []
        do {
            for try await event in source.events() { events.append(event) }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }

    private func eventually(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }

    nonisolated private static func image(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private static func decodedSize(_ data: Data) -> [Int] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [] }
        return [properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0]
    }

    /// The first block of the request's one message.
    private static func content(of body: [String: Any]) -> [String: Any]? {
        ((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first
    }

    private static func json(_ body: Data?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(body)) as? [String: Any])
    }

    private static let start = #"{"type":"message_start","message":{"id":"msg_1","type":"message","#
        + #""role":"assistant","model":"claude-haiku-5-5","content":[],"stop_reason":null,"#
        + #""usage":{"input_tokens":5,"output_tokens":1}}}"#
    private static let blockStart = #"{"type":"content_block_start","index":0,"#
        + #""content_block":{"type":"text","text":""}}"#
    private static let blockStop = #"{"type":"content_block_stop","index":0}"#
    private static let messageDelta = #"{"type":"message_delta","delta":{"stop_reason":"end_turn","#
        + #""stop_sequence":null},"usage":{"output_tokens":2}}"#
    private static let messageStop = #"{"type":"message_stop"}"#

    private static func text(_ text: String) -> String {
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}}"#
    }

    /// The start of an answer, up to its first text.
    private static func opening(_ text: String) -> Data {
        sse([("message_start", start), ("content_block_start", blockStart), ("content_block_delta", Self.text(text))])
    }

    /// The rest of an answer begun with `opening`.
    private static let closing = sse([("content_block_stop", blockStop), ("message_delta", messageDelta),
                                      ("message_stop", messageStop)])

    /// A whole answer of `text`.
    private static func whole(_ text: String) -> Data {
        opening(text) + closing
    }

    private static func sse(_ events: [(String, String)]) -> Data {
        Data(events.map { "event: \($0.0)\ndata: \($0.1)\n\n" }.joined().utf8)
    }
}

/// What a cloud engine read, in order.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []

    func note(_ call: String) {
        lock.withLock { list.append(call) }
    }

    var all: [String] { lock.withLock { list } }
}

/// A keychain read that waits until it is let go, whether or not its task is cancelled, as one the keychain asks the
/// person about does.
private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// What each request a cloud engine counted cost, in order.
private final class Counted: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Double?] = []

    func note(_ cost: Double?) {
        lock.withLock { list.append(cost) }
    }

    var costs: [Double?] { lock.withLock { list } }
}

/// The events read from a source so far.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [GenerationEvent] = []

    func note(_ event: GenerationEvent) {
        lock.withLock { list.append(event) }
    }

    var events: [GenerationEvent] { lock.withLock { list } }
}
