import CoreGraphics
import XCTest
@testable import Keeptide

/// What a person is asked before a request of theirs goes to a cloud model, and what starts once they answer: against
/// a real temporary store, engines the test drives, and Settings › AI's answers kept in a suite of the test's own. The
/// keys, text and models are synthetic, and nothing is sent anywhere.
@MainActor
final class AskingBeforeSendingTests: XCTestCase {
    private let claudeKey = APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd")
    private let otherClaudeKey = APIKey("sk-ant-api03-another-synthetic-key-for-tests-EfGh")
    private let info = GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5")
    private let french = Locale.Language(identifier: "fr")
    /// How a request ends that a coordinator given nothing to ask with doesn't send.
    private let unasked = GenerationError(kind: .engineUnavailable,
                                          message: "Keeptide couldn't ask before sending this, so nothing was sent.")

    private struct Fixture {
        let coordinator: DerivedTextCoordinator
        let controller: PersistenceController
        let store: DerivedTextStore
        let preferences: CloudModelPreferences
        let connections: ProviderConnections
        let recognizer: ScriptedRecognizer
        let translator: ScriptedTranslator
        let reads: ReadCount
    }

    /// A coordinator that asks as Settings › AI says, with an Anthropic key kept; or, unless `asking`, one given
    /// nothing to ask with. Each item's own text is `text`.
    private func fixture(asking: Bool = true,
                         text: @escaping @Sendable (ContentRef) async throws -> String = { _ in "Quarterly plan" })
        async throws -> Fixture {
        let directory = SearchTestSupport.directory()
        let controller = try PersistenceController(directory: directory)
        addTeardownBlock {
            try? await controller.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let store = DerivedTextStore(controller: controller)
        let suiteName = "AskingBeforeSendingTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                              list: ProvidersStandIn().list)
        _ = try await connections.keep(ProviderListing(key: claudeKey, provider: .anthropic, models: [],
                                                       listed: Date()))
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let reads = ReadCount()
        let coordinator = DerivedTextCoordinator(
            store: store, identity: try await controller.identity(), recognizer: recognizer,
            translator: translator, image: { _ in throw PreviewLoadError.couldNotDecodeImage },
            text: { ref in
                reads.note()
                return try await text(ref)
            }, consent: asking ? SendConsent(preferences: preferences, connections: connections) : nil)
        addTeardownBlock { await coordinator.stopAndDrain() }
        return Fixture(coordinator: coordinator, controller: controller, store: store, preferences: preferences,
                       connections: connections, recognizer: recognizer, translator: translator, reads: reads)
    }

    private func insertClip(_ text: String, into controller: PersistenceController) async throws -> ContentRef {
        let capture = try ContentStoreFixtures.capture([[("public.utf8-plain-text", Data(text.utf8))]])
        let item = ItemValue(title: text, captureID: capture.id, historyEligible: true, lastCopiedAt: Date(),
                             copyCount: 1)
        try await ContentStoreFixtures.insert(item, capture, into: controller)
        return ContentStoreFixtures.ref(item, capture)
    }

    /// Keeps the store's one writer, which reads go through too, busy for half a second. Returns once it holds it.
    private func occupyWriter(of controller: PersistenceController) async throws -> Task<Void, any Error> {
        let holding = expectation(description: "the writer is busy")
        let busy = Task.detached {
            try await controller.perform { _ in
                holding.fulfill()
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        await fulfillment(of: [holding], timeout: 5)
        return busy
    }

    /// The question shown for `source`'s `operation`, once it is.
    private func asked(_ coordinator: DerivedTextCoordinator, _ source: ContentRef,
                       _ operation: DerivedTextOperation = .translate, file: StaticString = #filePath,
                       line: UInt = #line) async throws -> SendQuestion {
        await waitUntil("the question is shown", file: file, line: line) {
            coordinator.question(for: source, operation: operation) != nil
        }
        return try XCTUnwrap(coordinator.question(for: source, operation: operation), file: file, line: line)
    }

    // MARK: Text

    func testTheFirstTextForAProviderIsAskedAboutAndGoesOnceSent() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()

        let job = fixture.coordinator.translate(source, to: french, using: cloud)

        XCTAssertNil(job, "Nothing starts before the person answers")
        let question = try await asked(fixture.coordinator, source)
        XCTAssertEqual(question.title, "Send this text to Anthropic?")
        XCTAssertTrue(question.message.contains("the 14 characters of this clip"), question.message)
        XCTAssertEqual(question.dontAskAgain, "Don't ask again for text sent to Anthropic")
        XCTAssertNil(cloud.text.request(0))
        XCTAssertNil(fixture.coordinator.question(for: source, operation: .extractText))
        XCTAssertTrue(fixture.coordinator.keepsAnswer(for: source, operation: .translate), "On as it is asked")
        fixture.coordinator.setKeepsAnswer(false, for: source, operation: .translate)

        fixture.coordinator.answer(for: source, operation: .translate, send: true)

        _ = try await startedTranslation(cloud.text, 0)
        let sent = try await XCTUnwrap(cloud.text.request(0)).text()
        XCTAssertEqual(sent, "Quarterly plan")
        XCTAssertEqual(fixture.reads.count, 1, "What the person was asked about is what goes, read once")
        XCTAssertNil(fixture.coordinator.question(for: source, operation: .translate))
        XCTAssertTrue(fixture.preferences.needsAsking(before: .text, to: .anthropic), "Nothing was kept")
    }

    func testCancellingSendsNothing() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(source, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, source)

        fixture.coordinator.answer(for: source, operation: .translate, send: false)

        XCTAssertNil(fixture.coordinator.question(for: source, operation: .translate))
        XCTAssertFalse(fixture.coordinator.isWaitingToStart(source, operation: .translate))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0))
    }

    func testDontAskAgainKeepsTheAnswerForTheProvider() async throws {
        let fixture = try await fixture()
        let first = try await insertClip("Quarterly plan", into: fixture.controller)
        let second = try await insertClip("Weekly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(first, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, first)

        fixture.coordinator.answer(for: first, operation: .translate, send: true)
        _ = try await startedTranslation(cloud.text, 0)
        fixture.coordinator.translate(second, to: french, using: cloud)

        _ = try await startedTranslation(cloud.text, 1)
        XCTAssertNil(fixture.coordinator.question(for: second, operation: .translate))
        XCTAssertFalse(fixture.preferences.needsAsking(before: .text, to: .anthropic))
    }

    func testTextThatLooksLikeAKeyIsAskedAboutWhateverWasAnswered() async throws {
        let key = "sk-" + "ant-api03-" + String(repeating: "q", count: 40)
        let fixture = try await fixture(text: { _ in "the key is " + key })
        fixture.preferences.remember(.text, to: .anthropic)
        let source = try await insertClip("Secret", into: fixture.controller)
        let cloud = SendingImageTranslator()

        fixture.coordinator.translate(source, to: french, using: cloud)

        let question = try await asked(fixture.coordinator, source)
        XCTAssertEqual(question.warning, "This text looks like it contains a password or key.")
        XCTAssertFalse(question.sendIsDefault)
        XCTAssertNil(question.dontAskAgain)
    }

    func testOnceAnsweredTextGoesAtOnce() async throws {
        let fixture = try await fixture()
        fixture.preferences.remember(.text, to: .anthropic)
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()

        fixture.coordinator.translate(source, to: french, using: cloud)

        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertNil(fixture.coordinator.question(for: source, operation: .translate))
        XCTAssertEqual(fixture.reads.count, 1)
    }

    func testALargeRequestSaysWhatItIsLikelyToCost() async throws {
        let fixture = try await fixture()
        fixture.preferences.remember(.text, to: .anthropic)
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        let request = ModelRequest(model: "claude-haiku-5-5", modelName: "Claude Haiku 5.5", instructions: "Translate.",
                                   input: .text("Quarterly plan"), maxOutputTokens: 8_192, thinking: nil, effort: nil)
        // 40,000 tokens in at $1 a million, and as many out as the request lets the model write, 8,192, at $5.
        cloud.estimate(CostEstimate(for: request, task: .translate, inputTokens: 40_000, counted: true,
                                    price: ModelPrice(input: 1, output: 5)))

        fixture.coordinator.translate(source, to: french, using: cloud)

        let question = try await asked(fixture.coordinator, source)
        XCTAssertEqual(question.cost, "Estimated cost: about $0.08.")
    }

    func testWhileTheTextIsReadTheRequestWaitsToStart() async throws {
        let gate = Gate()
        let fixture = try await fixture(text: { _ in
            await gate.wait()
            return "Quarterly plan"
        })
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()

        fixture.coordinator.translate(source, to: french, using: cloud)

        XCTAssertTrue(fixture.coordinator.isWaitingToStart(source, operation: .translate))
        await gate.open()
        _ = try await asked(fixture.coordinator, source)
        XCTAssertFalse(fixture.coordinator.isWaitingToStart(source, operation: .translate))
    }

    func testAStopWhileTheTextIsReadAsksNothing() async throws {
        let gate = Gate()
        let fixture = try await fixture(text: { _ in
            await gate.wait()
            return "Quarterly plan"
        })
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(source, to: french, using: cloud)

        fixture.coordinator.stop(source, operation: .translate)
        await gate.open()

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(fixture.coordinator.question(for: source, operation: .translate))
        XCTAssertFalse(fixture.coordinator.isWaitingToStart(source, operation: .translate))
        XCTAssertNil(cloud.text.request(0))
    }

    func testWithoutAKeyNothingIsAskedOrSentAndTheRequestSaysWhy() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let luna = SendingImageTranslator(model: CatalogModel(provider: .openAI, id: "gpt-6-luna",
                                                               displayName: "GPT-6 Luna", outputLimit: 8_192))

        fixture.coordinator.translate(source, to: french, using: luna)

        await waitUntil("the translation says why") {
            fixture.coordinator.outcome(for: source, operation: .translate)
                == .failed(ProviderConnections.noKey(for: .openAI))
        }
        XCTAssertNil(fixture.coordinator.question(for: source, operation: .translate))
        XCTAssertNil(luna.text.request(0), "Nothing is handed to the cloud model")
    }

    func testACoordinatorThatCantAskSendsNothingToACloudModel() async throws {
        let fixture = try await fixture(asking: false)
        let clip = try await insertClip("Quarterly plan", into: fixture.controller)
        let poster = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()

        XCTAssertNil(fixture.coordinator.translate(clip, to: french, using: cloud))
        XCTAssertNil(fixture.coordinator.extractText(from: poster, keepingLineBreaks: true, using: cloud))

        await waitUntil("both requests say why") {
            fixture.coordinator.outcome(for: clip, operation: .translate) == .failed(unasked)
                && fixture.coordinator.outcome(for: poster, operation: .extractText) == .failed(unasked)
        }
        XCTAssertNil(cloud.text.request(0), "Nothing is handed to the cloud model")
        XCTAssertNil(cloud.recognizer.source(0))
        XCTAssertEqual(fixture.reads.count, 0, "Nothing is even read to be asked about")
    }

    func testACoordinatorThatCantAskDoesntReadAndTranslateAnImageInOneRequest() async throws {
        let fixture = try await fixture(asking: false)
        let poster = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()

        fixture.coordinator.translateText(inImage: poster, to: french, keepingLineBreaks: true,
                                          recognizingWith: cloud, translatingWith: cloud)

        await waitUntil("the translation says why") {
            fixture.coordinator.outcome(for: poster, operation: .translate) == .failed(unasked)
        }
        XCTAssertNil(cloud.imageRequest(0), "Nothing is handed to the cloud model")
        XCTAssertNil(cloud.recognizer.source(0))
    }

    // MARK: Requests that can't go

    func testARequestThatCantGoSaysWhyWithoutReadingOrAskingAnything() async throws {
        let fixture = try await fixture()
        let clip = try await insertClip("Quarterly plan", into: fixture.controller)
        let poster = try await insertClip("Poster", into: fixture.controller)
        let refused = RefusedEngine(reason: ProviderConnections.noKey(for: .anthropic))

        XCTAssertNil(fixture.coordinator.translate(clip, to: french, using: refused))
        XCTAssertNil(fixture.coordinator.extractText(from: poster, keepingLineBreaks: true, using: refused))

        await waitUntil("both requests say why") {
            fixture.coordinator.outcome(for: clip, operation: .translate) == .failed(refused.reason)
                && fixture.coordinator.outcome(for: poster, operation: .extractText) == .failed(refused.reason)
        }
        XCTAssertNil(fixture.coordinator.question(for: clip, operation: .translate))
        XCTAssertNil(fixture.coordinator.question(for: poster, operation: .extractText))
        XCTAssertEqual(fixture.reads.count, 0, "Nothing is read to be asked about")
    }

    func testATranslationThatCantGoDoesntReadTheImageFirst() async throws {
        let fixture = try await fixture()
        let poster = try await insertClip("Poster", into: fixture.controller)
        let reader = SendingImageTranslator()
        let refused = RefusedEngine(reason: ProviderConnections.noKey(for: .openAI))

        fixture.coordinator.translateText(inImage: poster, to: french, keepingLineBreaks: true,
                                          recognizingWith: reader, translatingWith: refused)

        await waitUntil("the translation says why") {
            fixture.coordinator.outcome(for: poster, operation: .translate) == .failed(refused.reason)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(fixture.coordinator.question(for: poster, operation: .extractText), "Nothing is asked")
        XCTAssertNil(reader.recognizer.source(0), "The image isn't read")
        XCTAssertNil(fixture.recognizer.source(0))
    }

    func testARequestThatCantGoLeavesWhatWasMadeAsItIs() async throws {
        let fixture = try await fixture()
        let clip = try await insertClip("Quarterly plan", into: fixture.controller)
        fixture.coordinator.translate(clip, to: french)
        try await startedTranslation(fixture.translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                                 .delta("Plan trimestriel"), .finished(.completed))
        await waitUntil("the translation is kept") {
            if case .saved? = fixture.coordinator.outcome(for: clip, operation: .translate) { return true }
            return false
        }

        let refused = RefusedEngine(reason: ProviderConnections.noKey(for: .anthropic))
        fixture.coordinator.translateUnlessMade(clip, to: french, using: refused)

        try await Task.sleep(for: .milliseconds(200))
        let outcome = fixture.coordinator.outcome(for: clip, operation: .translate)
        guard case .saved? = outcome else { return XCTFail("What was made stays: \(String(describing: outcome))") }
    }

    func testARequestThatCantGoLeavesWhatTheStoreKeptAsItIs() async throws {
        let fixture = try await fixture()
        let clip = try await insertClip("Quarterly plan", into: fixture.controller)
        _ = try await fixture.store.save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Plan trimestriel"]),
            for: DerivedTextRequest(source: clip, operation: .translate, targetLanguage: "fr"))

        let refused = RefusedEngine(reason: ProviderConnections.noKey(for: .anthropic))
        fixture.coordinator.translateUnlessMade(clip, to: french, using: refused)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(fixture.coordinator.failure(for: clip, operation: .translate), "What was kept shows instead")
        XCTAssertNil(fixture.coordinator.outcome(for: clip, operation: .translate))
        let kept = await fixture.coordinator.savedResult(for: clip, operation: .translate)
        XCTAssertEqual(kept?.text, "Plan trimestriel")
    }

    func testARecognizerThatCantGoLeavesTheImageToATranslatorThatReadsImages() async throws {
        let fixture = try await fixture()
        fixture.preferences.remember(.image, to: .anthropic)
        let poster = try await insertClip("Poster", into: fixture.controller)
        let translator = SendingImageTranslator()
        let refused = RefusedEngine(reason: ProviderConnections.noKey(for: .openAI))

        fixture.coordinator.translateText(inImage: poster, to: french, keepingLineBreaks: true,
                                          recognizingWith: refused, translatingWith: translator)

        // Both stand for cloud models: the translator reads the image and translates it in one request.
        _ = try await startedImageTranslation(translator, 0)
    }

    func testAnImageKnownToHaveNoTextHasNothingToTranslateWhateverTheEngine() async throws {
        let fixture = try await fixture()
        let poster = try await insertClip("Blank", into: fixture.controller)
        fixture.coordinator.extractText(from: poster, keepingLineBreaks: true)
        await waitUntil("the image is read") { (fixture.recognizer.source(0)?.startCount ?? 0) > 0 }
        try XCTUnwrap(fixture.recognizer.source(0)).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .finished(.completed))
        await waitUntil("the image has no text") {
            fixture.coordinator.outcome(for: poster, operation: .extractText) == .noText
        }

        fixture.coordinator.translateText(inImage: poster, to: french, keepingLineBreaks: true,
                                          translatingWith: RefusedEngine(reason: .contentUnavailable))

        await waitUntil("there is nothing to translate") {
            fixture.coordinator.outcome(for: poster, operation: .translate) == .noText
        }
    }

    func testEachQuestionKeepsItsOwnDontAskAgain() async throws {
        let fixture = try await fixture()
        let first = try await insertClip("First plan", into: fixture.controller)
        let second = try await insertClip("Second plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(first, to: french, using: cloud)
        fixture.coordinator.translate(second, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, first)
        _ = try await asked(fixture.coordinator, second)
        XCTAssertTrue(fixture.coordinator.keepsAnswer(for: first, operation: .translate), "On as it is asked")

        fixture.coordinator.setKeepsAnswer(false, for: first, operation: .translate)

        XCTAssertFalse(fixture.coordinator.keepsAnswer(for: first, operation: .translate))
        XCTAssertTrue(fixture.coordinator.keepsAnswer(for: second, operation: .translate), "Each question its own")
        // Asked again, a question starts on, whatever the one before said.
        fixture.coordinator.answer(for: first, operation: .translate, send: false)
        fixture.coordinator.translate(first, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, first)
        XCTAssertTrue(fixture.coordinator.keepsAnswer(for: first, operation: .translate))
    }

    func testAQuestionAskedAgainKeepsDontAskAgainOffUntilItIsAnswered() async throws {
        let fixture = try await fixture()
        let clip = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(clip, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, clip)
        fixture.coordinator.setKeepsAnswer(false, for: clip, operation: .translate)

        // Asked again before it is answered, as in another layout or language.
        fixture.coordinator.translate(clip, to: french, using: cloud)

        _ = try await asked(fixture.coordinator, clip)
        XCTAssertFalse(fixture.coordinator.keepsAnswer(for: clip, operation: .translate), "Still off")
        fixture.coordinator.answer(for: clip, operation: .translate, send: true)
        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertTrue(fixture.preferences.needsAsking(before: .text, to: .anthropic), "Nothing was kept")
    }

    func testPuttingTheQuestionsAwayDropsATranslationWaitingForTheImagesText() async throws {
        let fixture = try await fixture()
        let poster = try await insertClip("Poster", into: fixture.controller)
        let reader = SendingImageTranslator()
        // A translator that reads no images translates the text read first.
        let translator = SendingImageTranslator(readsImages: false)
        fixture.coordinator.translateText(inImage: poster, to: french, keepingLineBreaks: true,
                                          recognizingWith: reader, translatingWith: translator)
        await waitUntil("the translation waits for the image's text") {
            fixture.coordinator.translationWaitingForText(poster) != nil
        }

        fixture.coordinator.putAwayQuestions()

        XCTAssertNil(fixture.coordinator.translationWaitingForText(poster))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(fixture.coordinator.question(for: poster, operation: .extractText))
        XCTAssertNil(reader.recognizer.source(0))
        XCTAssertNil(translator.text.request(0))
    }

    func testPuttingTheQuestionsAwayDropsARequestToACloudModelStillReadingTheStore() async throws {
        let fixture = try await fixture()
        let clip = try await insertClip("Quarterly plan", into: fixture.controller)
        let other = try await insertClip("Second plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translateUnlessMade(clip, to: french, using: cloud)
        fixture.coordinator.translateUnlessMade(other, to: french)

        fixture.coordinator.putAwayQuestions()

        // The request on this Mac goes on; the one to a cloud model would only have asked.
        _ = try await startedTranslation(fixture.translator, 0)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(fixture.coordinator.question(for: clip, operation: .translate))
        XCTAssertFalse(fixture.coordinator.isWaitingToStart(clip, operation: .translate))
        XCTAssertNil(cloud.text.request(0))
    }

    func testPuttingTheQuestionsAwaySendsNothing() async throws {
        let fixture = try await fixture()
        let clip = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(clip, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, clip)

        fixture.coordinator.putAwayQuestions()

        XCTAssertNil(fixture.coordinator.question(for: clip, operation: .translate))
        XCTAssertFalse(fixture.coordinator.isWaitingToStart(clip, operation: .translate))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0))
    }

    func testTextThatCantBeReadIsntSentWhenItCanBeReadLater() async throws {
        let attempts = ReadCount()
        let fixture = try await fixture(text: { _ in
            attempts.note()
            if attempts.count == 1 { throw StoreError.notFound }
            return "Quarterly plan"
        })
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()

        fixture.coordinator.translate(source, to: french, using: cloud)

        await waitUntil("the translation says why") {
            fixture.coordinator.outcome(for: source, operation: .translate) == .failed(.contentUnavailable)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0), "Nothing is handed to the cloud model")
        XCTAssertEqual(attempts.count, 1)
    }

    func testARequestDecidedUnderAKeySinceReplacedSendsNothingWhenItsTurnComes() async throws {
        let fixture = try await fixture()
        fixture.preferences.remember(.text, to: .anthropic)
        let cloud = SendingImageTranslator()
        var sources: [ContentRef] = []
        for index in 0..<4 { sources.append(try await insertClip("Clip \(index)", into: fixture.controller)) }
        // Three requests to cloud models go at once; the fourth waits for its turn.
        for source in sources { fixture.coordinator.translate(source, to: french, using: cloud) }
        let first = try await startedTranslation(cloud.text, 0)
        await waitUntil("the fourth waits") { cloud.text.request(3) != nil }
        let waiting = try XCTUnwrap(sources.first {
            fixture.coordinator.job(for: $0, operation: .translate)?.hasStarted == false
        })

        _ = try await fixture.connections.keep(ProviderListing(key: otherClaudeKey, provider: .anthropic, models: [],
                                                               listed: Date()))
        first.send(.started(info), .delta("Plan"), .finished(.completed))

        let changed = GenerationError(kind: .keyChanged, message: "The Anthropic API key changed. Try again.")
        await waitUntil("the one that waited says why") {
            fixture.coordinator.outcome(for: waiting, operation: .translate) == .failed(changed)
        }
        XCTAssertEqual(cloud.text.request(3)?.generation.startCount, 0, "Nothing went with the new key")
    }

    // MARK: Images

    func testAnImageIsAskedAboutBeforeItIsRead() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()

        XCTAssertNil(fixture.coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud))

        let question = try await asked(fixture.coordinator, source, .extractText)
        XCTAssertEqual(question.title, "Send this image to Anthropic?")
        XCTAssertNil(cloud.recognizer.source(0))
        XCTAssertEqual(fixture.reads.count, 0, "An image has no text to read first")
        fixture.coordinator.answer(for: source, operation: .extractText, send: true)
        _ = try await startedSource(cloud.recognizer, 0)
    }

    func testReadingAndTranslatingAnImageInOneRequestAsksAboutTheImageForTheTranslator() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()

        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     recognizingWith: ScriptedRecognizer(tier: .cloud),
                                                     translatingWith: cloud)

        let question = try await asked(fixture.coordinator, source)
        XCTAssertEqual(question.title, "Send this image to Anthropic?")
        XCTAssertNil(cloud.imageRequest(0))
        fixture.coordinator.answer(for: source, operation: .translate, send: true)
        _ = try await startedImageTranslation(cloud, 0)
    }

    func testTextReadOnThisMacIsAskedAboutBeforeItIsTranslated() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()

        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     translatingWith: cloud)
        try await startedSource(fixture.recognizer, 0).send(.started(info), .delta("Open daily"), .finished(.completed))

        let question = try await asked(fixture.coordinator, source)
        XCTAssertEqual(question.title, "Send this text to Anthropic?")
        XCTAssertTrue(question.message.contains("the 10 characters of this clip"), question.message)
        fixture.coordinator.answer(for: source, operation: .translate, send: true)
        _ = try await startedTranslation(cloud.text, 0)
        let sent = try await XCTUnwrap(cloud.text.request(0)).text()
        XCTAssertEqual(sent, "Open daily")
    }

    func testTheTranslationColumnShowsTheQuestionTheRecognitionItWaitsForAsks() async throws {
        let fixture = try await fixture()
        let first = try await insertClip("Poster", into: fixture.controller)
        let second = try await insertClip("Sign", into: fixture.controller)
        let reader = SendingImageTranslator()
        let translator = SendingImageTranslator(readsImages: false)

        // The image is read by one cloud model and its text translated by another, which reads no images.
        fixture.coordinator.translateImageUnlessMade(first, to: french, keepingLineBreaks: true,
                                                     recognizingWith: reader, translatingWith: translator)

        let question = try await asked(fixture.coordinator, first)
        XCTAssertEqual(question.title, "Send this image to Anthropic?")
        XCTAssertNotNil(fixture.coordinator.question(for: first, operation: .extractText))
        // Sent without keeping the answer, so that the next image is asked about too.
        fixture.coordinator.setKeepsAnswer(false, for: first, operation: .translate)
        fixture.coordinator.answer(for: first, operation: .translate, send: true)
        _ = try await startedSource(reader.recognizer, 0)
        // Cancelled there, the translation that waited for it goes too.
        fixture.coordinator.translateImageUnlessMade(second, to: french, keepingLineBreaks: true,
                                                     recognizingWith: reader, translatingWith: translator)
        _ = try await asked(fixture.coordinator, second)
        fixture.coordinator.answer(for: second, operation: .translate, send: false)
        XCTAssertNil(fixture.coordinator.translationWaitingForText(second))
        XCTAssertNil(fixture.coordinator.question(for: second, operation: .extractText))
    }

    func testAWholeTextReadInOneRequestWithoutATranslationIsAskedAboutBeforeItIsTranslated() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     recognizingWith: ScriptedRecognizer(tier: .cloud),
                                                     translatingWith: cloud)
        _ = try await asked(fixture.coordinator, source)
        fixture.coordinator.answer(for: source, operation: .translate, send: true)

        try await startedImageTranslation(cloud, 0).send(
            .started(info), .delta("<\(PromptTask.imageTextTag)>Open daily</\(PromptTask.imageTextTag)>"),
            .finished(.completed))

        let question = try await asked(fixture.coordinator, source)
        XCTAssertEqual(question.title, "Send this text to Anthropic?")
        XCTAssertTrue(question.message.contains("the 10 characters of this clip"), question.message)
        XCTAssertNil(cloud.text.request(0))
    }

    func testEveryRequestIsAskedAboutWhileSettingsSaysSo() async throws {
        let fixture = try await fixture()
        fixture.preferences.askBeforeSending = .everyTime
        let first = try await insertClip("First", into: fixture.controller)
        let second = try await insertClip("Second", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(first, to: french, using: cloud)
        let question = try await asked(fixture.coordinator, first)
        XCTAssertNil(question.dontAskAgain)

        fixture.coordinator.answer(for: first, operation: .translate, send: true)
        fixture.coordinator.translate(second, to: french, using: cloud)

        _ = try await asked(fixture.coordinator, second)
    }

    // MARK: Putting a question away

    func testANewerTranslationPutsAwayTheQuestionOfTheOneBefore() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let reader = SendingImageTranslator()
        let textOnly = SendingImageTranslator(readsImages: false)
        // French, read and translated in one request.
        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     recognizingWith: ScriptedRecognizer(tier: .cloud),
                                                     translatingWith: reader)
        _ = try await asked(fixture.coordinator, source)

        // German, read by one cloud model and its text translated by another.
        fixture.coordinator.translateText(inImage: source, to: Locale.Language(identifier: "de"),
                                          keepingLineBreaks: true, recognizingWith: reader, translatingWith: textOnly)

        _ = try await asked(fixture.coordinator, source, .extractText)
        fixture.coordinator.answer(for: source, operation: .translate, send: true)
        _ = try await startedSource(reader.recognizer, 0)
        XCTAssertNil(reader.imageRequest(0), "The question before was put away")
        XCTAssertEqual(fixture.coordinator.translationWaitingForText(source), Locale.Language(identifier: "de"))
    }

    func testStoppingARecognitionOnlyAskedAboutStopsTheTranslationWaitingForIt() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let reader = SendingImageTranslator()
        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     recognizingWith: reader,
                                                     translatingWith: SendingImageTranslator(readsImages: false))
        _ = try await asked(fixture.coordinator, source, .extractText)

        fixture.coordinator.stop(source, operation: .extractText)

        XCTAssertNil(fixture.coordinator.question(for: source, operation: .translate))
        XCTAssertNil(fixture.coordinator.translationWaitingForText(source))
    }

    func testStoppingARecognitionAskedAboutStopsTheTranslationWaitingForItWhateverRunsInTheBackground() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let reader = SendingImageTranslator()
        fixture.coordinator.extractAutomatically(source, keepingLineBreaks: true)
        _ = try await startedSource(fixture.recognizer, 0)
        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     recognizingWith: reader,
                                                     translatingWith: SendingImageTranslator(readsImages: false))
        _ = try await asked(fixture.coordinator, source, .extractText)

        fixture.coordinator.stop(source, operation: .extractText)

        XCTAssertNil(fixture.coordinator.translationWaitingForText(source))
    }

    func testARequestMadeWhileAnotherReadsTheStoreIsTheOneAskedAbout() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        let busy = try await occupyWriter(of: fixture.controller)
        // Asked for in French unless made, while the store is busy; then in German at once.
        fixture.coordinator.translateUnlessMade(source, to: french, using: cloud)
        fixture.coordinator.translate(source, to: Locale.Language(identifier: "de"), using: cloud)
        try await busy.value
        // The request that read the store has had its turn.
        try await Task.sleep(for: .milliseconds(200))

        _ = try await asked(fixture.coordinator, source)
        fixture.coordinator.answer(for: source, operation: .translate, send: true)

        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertEqual(cloud.text.request(0)?.target, Locale.Language(identifier: "de"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(1))
    }

    func testReadingAnImageInOneRequestPutsAwayTheQuestionOfItsRecognition() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        _ = try await asked(fixture.coordinator, source, .extractText)
        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     recognizingWith: ScriptedRecognizer(tier: .cloud),
                                                     translatingWith: cloud)
        _ = try await asked(fixture.coordinator, source)

        fixture.coordinator.answer(for: source, operation: .translate, send: true)

        _ = try await startedImageTranslation(cloud, 0)
        XCTAssertNil(fixture.coordinator.question(for: source, operation: .extractText))
    }

    func testCancellingFromTheTextColumnStopsTheTranslationWaitingForIt() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Poster", into: fixture.controller)
        let reader = SendingImageTranslator()
        fixture.coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true,
                                                     recognizingWith: reader,
                                                     translatingWith: SendingImageTranslator(readsImages: false))
        _ = try await asked(fixture.coordinator, source, .extractText)

        fixture.coordinator.answer(for: source, operation: .extractText, send: false)

        XCTAssertNil(fixture.coordinator.translationWaitingForText(source))
        XCTAssertNil(reader.recognizer.source(0))
    }

    func testARecognitionInTheBackgroundDoesntDecideWhatAPersonIsAskedAbout() async throws {
        let fixture = try await fixture()
        let image = try await insertClip("Poster", into: fixture.controller)
        let reader = SendingImageTranslator()
        let textOnly = SendingImageTranslator(readsImages: false)
        fixture.coordinator.extractAutomatically(image, keepingLineBreaks: true)
        let background = try await startedSource(fixture.recognizer, 0)
        // Read by a cloud model, which the person is asked about, and translated by another.
        fixture.coordinator.translateImageUnlessMade(image, to: french, keepingLineBreaks: true,
                                                     recognizingWith: reader, translatingWith: textOnly)
        _ = try await asked(fixture.coordinator, image, .extractText)

        background.send(.started(info), .delta("Open daily"), .finished(.completed))

        await waitUntil("the text read in the background is kept") {
            fixture.coordinator.outcome(for: image, operation: .extractText) != nil
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.coordinator.question(for: image, operation: .translate)?.title,
                       "Send this image to Anthropic?", "The person is still asked about the image")
        XCTAssertNil(textOnly.text.request(0))
    }

    func testNothingStartsInTheBackgroundWhileAPersonIsAsked() async throws {
        let french = "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."
        let fixture = try await fixture(text: { _ in french })
        fixture.translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let copied = try await insertClip("Copied", into: fixture.controller)
        let image = try await insertClip("Poster", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(copied, to: Locale.Language(identifier: "en"), using: cloud)
        fixture.coordinator.extractText(from: image, keepingLineBreaks: true, using: cloud)
        _ = try await asked(fixture.coordinator, copied)
        _ = try await asked(fixture.coordinator, image, .extractText)

        fixture.coordinator.translateAutomatically(copied, fixed: nil, lastUsed: "zh-Hans")
        fixture.coordinator.extractAutomatically(image, keepingLineBreaks: true)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(fixture.translator.request(0))
        XCTAssertNil(fixture.recognizer.source(0))
        XCTAssertNotNil(fixture.coordinator.question(for: copied, operation: .translate))
        XCTAssertNotNil(fixture.coordinator.question(for: image, operation: .extractText))
    }

    func testAPersonsRequestStopOrClosingPutsTheQuestionAway() async throws {
        let fixture = try await fixture()
        let first = try await insertClip("First", into: fixture.controller)
        let second = try await insertClip("Second", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(first, to: french, using: cloud)
        fixture.coordinator.translate(second, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, first)
        _ = try await asked(fixture.coordinator, second)

        // Asked for again on this Mac, and stopped.
        fixture.coordinator.translate(first, to: french)
        fixture.coordinator.stop(second, operation: .translate)

        XCTAssertNil(fixture.coordinator.question(for: first, operation: .translate))
        XCTAssertNil(fixture.coordinator.question(for: second, operation: .translate))
        fixture.coordinator.translate(second, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, second)
        await fixture.coordinator.stopAndDrain()
        XCTAssertNil(fixture.coordinator.question(for: second, operation: .translate))
        fixture.coordinator.answer(for: second, operation: .translate, send: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0))
    }

    func testAQuestionAskedUnderAKeySinceReplacedIsPutAwayAndSendsNothing() async throws {
        let fixture = try await fixture()
        let source = try await insertClip("Quarterly plan", into: fixture.controller)
        let cloud = SendingImageTranslator()
        fixture.coordinator.translate(source, to: french, using: cloud)
        _ = try await asked(fixture.coordinator, source)

        _ = try await fixture.connections.keep(ProviderListing(key: otherClaudeKey, provider: .anthropic, models: [],
                                                               listed: Date()))

        XCTAssertNil(fixture.coordinator.question(for: source, operation: .translate))
        fixture.coordinator.answer(for: source, operation: .translate, send: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0))
        XCTAssertTrue(fixture.preferences.needsAsking(before: .text, to: .anthropic))
    }
}

/// How many times an item's text was read.
private final class ReadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0

    func note() {
        lock.withLock { reads += 1 }
    }

    var count: Int { lock.withLock { reads } }
}

/// A read that waits until the test lets it go.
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
