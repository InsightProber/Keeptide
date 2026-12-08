import XCTest
@testable import Keeptide

/// The engine each of a person's requests goes to, as Settings › AI chose it: kept in a suite of preferences of the
/// test's own, with keys held in a stand-in for the keychain and a client that answers through a stand-in. The keys
/// are synthetic, and nothing is sent anywhere.
@MainActor
final class RequestEnginesTests: XCTestCase {
    private static let haiku = RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true)
    private let claudeKey = APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd")
    private let otherClaudeKey = APIKey("sk-ant-api03-another-synthetic-key-for-tests-EfGh")
    private let openAIKey = APIKey("sk-proj-synthetic-key-for-tests-only-0123-WxYz")

    private struct Fixture {
        var engines: RequestEngines
        let preferences: CloudModelPreferences
        let connections: ProviderConnections
        let keychain: KeychainStandIn
    }

    /// Request engines with Anthropic's key kept, and `listed` the models it listed for the key, or nil for a key kept
    /// without them. `requests` sends a person's requests; nil for a launch that sends none.
    private func fixture(listed: [RemoteModel]? = [RequestEnginesTests.haiku],
                         requests: ModelClient? = ModelClient(protocolClasses: [StubService.self]))
        async throws -> Fixture {
        let suiteName = "RequestEnginesTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let keychain = KeychainStandIn()
        let preferences = CloudModelPreferences(defaults: defaults)
        let connections = ProviderConnections(defaults: defaults, keys: KeychainCredentialStore(keychain: keychain),
                                              list: ProvidersStandIn().list, requests: requests)
        if let listed {
            _ = try await connections.keep(ProviderListing(key: claudeKey, provider: .anthropic, models: listed,
                                                           listed: Date()))
        } else {
            _ = try await connections.keep(claudeKey, for: .anthropic)
        }
        let engines = RequestEngines(preferences: preferences, connections: connections,
                                     languages: { [Locale.Language(identifier: "fr")] },
                                     preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        return Fixture(engines: engines, preferences: preferences, connections: connections, keychain: keychain)
    }

    func testAPersonMayChooseThisMacOrAProviderWithAKeyForOneRequest() async throws {
        let fixture = try await fixture()
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))

        // Settings chose this Mac for the task; Anthropic, with its key, offers the model chosen for the task there.
        XCTAssertEqual(fixture.engines.choices(for: .translate), [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false,
                                readsImages: true),
        ])
        // Chosen for one request, the provider's model is its engine, whatever Settings chose for the task.
        let engine = try fixture.engines.engine(for: .translate, from: .anthropic).get()
        XCTAssertEqual(engine.model.id, "claude-haiku-5-5")
        XCTAssertEqual(fixture.preferences.engine(for: .translate), .onThisMac, "Settings is as it was")
        // A provider without a key can't be asked.
        XCTAssertThrowsError(try fixture.engines.engine(for: .translate, from: .openAI).get()) {
            XCTAssertEqual($0 as? GenerationError, ProviderConnections.noKey(for: .openAI))
        }
        // Where Settings chose Anthropic, it is the task's own.
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertEqual(fixture.engines.choices(for: .translate).map(\.isDefault), [false, true])
    }

    func testAProviderWithNoModelForTheTaskIsOfferedByItsNameAndSaysWhyItCantGo() async throws {
        let fixture = try await fixture()

        // Offered, it can't be chosen: what to set right says why.
        XCTAssertEqual(fixture.engines.choices(for: .extractText).last,
                       RequestEngineOption(choice: .cloud(.anthropic), title: "Anthropic", isDefault: false,
                                           help: "Choose which Anthropic model to use in Settings › AI."))
        XCTAssertThrowsError(try fixture.engines.engine(for: .extractText, from: .anthropic).get()) {
            XCTAssertEqual(($0 as? GenerationError)?.kind, .modelUnavailable)
        }
        // A model the provider no longer offers for the task is said by its name.
        XCTAssertTrue(fixture.preferences.setModel("claude-retired-1", for: .translate, from: .anthropic))
        let retired = try XCTUnwrap(fixture.engines.choices(for: .translate).last)
        XCTAssertEqual(retired.title, "Anthropic")
        XCTAssertEqual(retired.help,
                       "claude-retired-1 is no longer available. Choose another model in Settings › AI.")
    }

    func testWhetherThereIsAChoiceIsKnownWithoutNamingTheModels() async throws {
        let fixture = try await fixture()
        func agrees(_ task: DerivedTextOperation, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(fixture.engines.offersChoice(for: task), fixture.engines.choices(for: task).count > 1,
                           file: file, line: line)
        }

        // A provider with a key is offered for every task.
        XCTAssertTrue(fixture.engines.offersChoice(for: .translate))
        agrees(.translate)
        agrees(.extractText)
        // Without one, only where Settings chose a cloud model for the task.
        try await fixture.connections.remove(.anthropic)
        XCTAssertFalse(fixture.engines.offersChoice(for: .translate))
        agrees(.translate)
        fixture.preferences.setEngine(.cloud(.openAI), for: .translate)
        XCTAssertTrue(fixture.engines.offersChoice(for: .translate))
        agrees(.translate)
        XCTAssertFalse(fixture.engines.offersChoice(for: .extractText))
        agrees(.extractText)
    }

    func testWhereSettingsChoseAProviderWithoutAKeyItIsTheDefaultThatCantBeChosen() async throws {
        let fixture = try await fixture()
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        fixture.preferences.setEngine(.cloud(.openAI), for: .translate)

        XCTAssertEqual(fixture.engines.choices(for: .translate), [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false,
                                readsImages: true),
            RequestEngineOption(choice: .cloud(.openAI), title: "OpenAI", isDefault: true,
                                help: "Add an API key for OpenAI in Settings › AI."),
        ])
        // Without a key, only this Mac is offered.
        try await fixture.connections.remove(.anthropic)
        fixture.preferences.setEngine(.onThisMac, for: .translate)
        XCTAssertEqual(fixture.engines.choices(for: .translate),
                       [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)])
    }

    func testATaskOnThisMacHasNoEngineOfItsOwn() async throws {
        let fixture = try await fixture()

        XCTAssertNil(try fixture.engines.engine(for: .translate).get())
        XCTAssertNil(try fixture.engines.engine(for: .extractText).get())
    }

    func testTheCloudModelChosenForATaskIsItsEngineWithThePersonsPromptsAndKey() async throws {
        let fixture = try await fixture()
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        try fixture.preferences.prompts.save("Make {source_language} into {target_language}, briefly.",
                                             for: .translation)
        try fixture.preferences.prompts.save("Read every word in the image.", for: .textRecognition)

        let engine = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())

        XCTAssertEqual(engine.model.id, "claude-haiku-5-5")
        XCTAssertEqual(engine.model.provider, .anthropic)
        XCTAssertEqual(engine.prompts.translation, "Make {source_language} into {target_language}, briefly.")
        XCTAssertEqual(engine.prompts.textRecognition, "Read every word in the image.")
        XCTAssertEqual(engine.preferredLanguages.first, Locale.Language(identifier: "zh-Hans-CN"))
        let key = try await engine.key()
        XCTAssertEqual(key.value, claudeKey.value)
        XCTAssertNil(try fixture.engines.engine(for: .extractText).get(), "Each task is chosen for on its own")
    }

    func testEachTaskGoesToTheProviderChosenForIt() async throws {
        let fixture = try await fixture()
        let luna = RemoteModel(id: "gpt-6-luna", displayName: "GPT-6 Luna", readsImages: true)
        _ = try await fixture.connections.keep(ProviderListing(key: openAIKey, provider: .openAI, models: [luna],
                                                               listed: Date()))
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        fixture.preferences.setEngine(.cloud(.openAI), for: .extractText)
        XCTAssertTrue(fixture.preferences.setModel("gpt-6-luna", for: .extractText, from: .openAI))

        let translator = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())
        let reader = try XCTUnwrap(try fixture.engines.engine(for: .extractText).get())

        XCTAssertEqual(translator.model.provider, .anthropic)
        XCTAssertEqual(reader.model.id, "gpt-6-luna")
        XCTAssertEqual(reader.model.provider, .openAI)
        let claude = try await translator.key()
        let openAI = try await reader.key()
        XCTAssertEqual(claude.value, claudeKey.value)
        XCTAssertEqual(openAI.value, openAIKey.value, "Each provider's own key")
    }

    func testEachRequestAnsweredCountsInTheMonthsUsage() async throws {
        let fixture = try await fixture()
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        let engine = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())

        engine.countRequest(0.002)
        engine.countRequest(nil)

        await waitUntil("both requests are counted") { fixture.preferences.usage(asOf: Date()).requests == 2 }
        let usage = fixture.preferences.usage(asOf: Date())
        XCTAssertEqual(usage.dollars, 0.002, accuracy: 1e-9)
        XCTAssertEqual(usage.unpriced, 1, "A request whose cost isn't known is counted as one")
    }

    func testATasksDestinationIsWhereSettingsChoseOrWhyARequestCantGoThere() async throws {
        // A launch that sends no requests still says where one would go, as an example request shows.
        let fixture = try await fixture(requests: nil)
        XCTAssertEqual(fixture.engines.destination(for: .translate), .success(nil), "On this Mac")
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        XCTAssertEqual(fixture.engines.destination(for: .translate), .success(nil),
                       "A model chosen at a provider the task doesn't use")

        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        guard case .success(let model?) = fixture.engines.destination(for: .translate) else {
            return XCTFail("No model for translation")
        }
        XCTAssertEqual(model.id, "claude-haiku-5-5")
        XCTAssertEqual(fixture.engines.destination(for: .extractText), .success(nil), "Each task on its own")

        XCTAssertTrue(fixture.preferences.setModel("claude-sonnet-5-5", for: .translate, from: .anthropic))
        let unlisted = "Claude Sonnet 5.5 is no longer available. Choose another model in Settings › AI."
        XCTAssertEqual(fixture.engines.destination(for: .translate),
                       .failure(GenerationError(kind: .modelUnavailable, message: unlisted)))
        fixture.preferences.setEngine(.cloud(.openAI), for: .extractText)
        XCTAssertEqual(fixture.engines.destination(for: .extractText),
                       .failure(ProviderConnections.noKey(for: .openAI)))
    }

    func testATasksDestinationIsTheModelItsEngineSendsTo() async throws {
        let fixture = try await fixture()
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))

        let engine = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())
        XCTAssertEqual(fixture.engines.destination(for: .translate), .success(engine.model))
    }

    func testWithNoModelChosenNothingCanBeSent() async throws {
        let fixture = try await fixture()
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)

        assertUnavailable(fixture.engines, .translate, "Choose which Anthropic model to use in Settings › AI.")
    }

    func testAModelTheProviderNoLongerListsCantBeSentTo() async throws {
        let fixture = try await fixture()
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-sonnet-5-5", for: .translate, from: .anthropic))

        assertUnavailable(fixture.engines, .translate,
                          "Claude Sonnet 5.5 is no longer available. Choose another model in Settings › AI.")
    }

    func testAModelPastItsShutDownCantBeSentTo() async throws {
        let shutDown = Date(timeIntervalSince1970: 2_000_000_000)
        let leaving = RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true,
                                  shutDown: shutDown)
        var fixture = try await fixture(listed: [leaving])
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))

        fixture.engines.now = { shutDown.addingTimeInterval(-60) }
        XCTAssertNotNil(try fixture.engines.engine(for: .translate).get(), "Sent to until its shut-down")
        fixture.engines.now = { shutDown.addingTimeInterval(60) }
        assertUnavailable(fixture.engines, .translate,
                          "Claude Haiku 5.5 is no longer available. Choose another model in Settings › AI.")
    }

    func testTheTextInAnImageGoesOnlyToAModelThatReadsImages() async throws {
        let textOnly = RemoteModel(id: "claude-text-5", displayName: "Claude Text 5", readsImages: false)
        let fixture = try await fixture(listed: [Self.haiku, textOnly])
        fixture.preferences.setEngine(.cloud(.anthropic), for: .extractText)
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-text-5", for: .extractText, from: .anthropic))
        XCTAssertTrue(fixture.preferences.setModel("claude-text-5", for: .translate, from: .anthropic))

        assertUnavailable(fixture.engines, .extractText,
                          "Claude Text 5 doesn't read images. Choose another model in Settings › AI.")
        XCTAssertEqual(try fixture.engines.engine(for: .translate).get()?.model.id, "claude-text-5",
                       "Text goes to a model that reads no images")
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .extractText, from: .anthropic))
        XCTAssertEqual(try fixture.engines.engine(for: .extractText).get()?.model.id, "claude-haiku-5-5")
    }

    func testAModelMadeForOtherWorkCantBeSentTo() async throws {
        let fixture = try await fixture()
        let painter = RemoteModel(id: "gpt-image-2", displayName: "GPT Image 2")
        _ = try await fixture.connections.keep(ProviderListing(key: openAIKey, provider: .openAI, models: [painter],
                                                               listed: Date()))
        fixture.preferences.setEngine(.cloud(.openAI), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("gpt-image-2", for: .translate, from: .openAI))

        assertUnavailable(fixture.engines, .translate,
                          "GPT Image 2 isn't supported. Choose another model in Settings › AI.")
    }

    func testBeforeTheModelsAreListedTheModelChosenGoesAsChosen() async throws {
        let fixture = try await fixture(listed: nil)
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-sonnet-5-5", for: .translate, from: .anthropic))

        let engine = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())

        XCTAssertNil(fixture.connections.listed[.anthropic])
        XCTAssertEqual(engine.model.id, "claude-sonnet-5-5")
    }

    func testAProviderWithoutAKeyCantBeSentTo() async throws {
        let fixture = try await fixture()
        fixture.preferences.setEngine(.cloud(.openAI), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("gpt-6-luna", for: .translate, from: .openAI))

        XCTAssertThrowsError(try fixture.engines.engine(for: .translate).get()) { error in
            let noKey = GenerationError(kind: .keyUnavailable, message: "Add an API key for OpenAI in Settings › AI.")
            XCTAssertEqual(error as? GenerationError, noKey)
        }
    }

    func testTheKeyIsReadAsTheRequestIsSentWhileItIsStillTheKeyThereWas() async throws {
        let fixture = try await fixture()
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        let reads = fixture.keychain.queried.count

        let engine = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())

        XCTAssertEqual(fixture.keychain.queried.count, reads, "Nothing is read as the engine is made")
        let key = try await engine.key()
        XCTAssertEqual(key.value, claudeKey.value)
        XCTAssertGreaterThan(fixture.keychain.queried.count, reads)

        _ = try await fixture.connections.keep(ProviderListing(key: otherClaudeKey, provider: .anthropic,
                                                               models: [Self.haiku], listed: Date()))

        await assertKeyChanged(engine)
        let replaced = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())
        let other = try await replaced.key()
        XCTAssertEqual(other.value, otherClaudeKey.value)
        try await fixture.connections.remove(.anthropic)
        await assertKeyChanged(replaced)
    }

    func testALaunchThatReachesNoProviderSendsNothing() async throws {
        let fixture = try await fixture(requests: nil)
        fixture.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))

        XCTAssertThrowsError(try fixture.engines.engine(for: .translate).get()) { error in
            XCTAssertEqual(error as? GenerationError,
                           GenerationError(kind: .network, message: "Can't reach api.anthropic.com."))
        }
    }

    // MARK: Where a request goes, as the item that makes it says

    private static let here = RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)
    private static let reader = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5",
                                                    isDefault: false, readsImages: true)
    private static let luna = RequestEngineOption(choice: .cloud(.openAI), title: "GPT-6 Luna", isDefault: false)
    private static let noKey = "Add an API key for OpenAI in Settings › AI."

    func testARequestNamesTheCloudModelThatMakesItOrWhyItCantGo() {
        XCTAssertEqual(RequestDestination(.extractText, maker: nil), RequestDestination())
        XCTAssertEqual(RequestDestination(.extractText, maker: Self.here), RequestDestination())
        XCTAssertEqual(RequestDestination(.translate, maker: Self.luna), RequestDestination(models: ["GPT-6 Luna"]))
        var cantGo = Self.luna
        cantGo.help = Self.noKey
        XCTAssertEqual(RequestDestination(.translate, maker: cantGo),
                       RequestDestination(models: ["GPT-6 Luna"], unavailable: Self.noKey))
        // Only a translation reads an image first.
        XCTAssertEqual(RequestDestination(.extractText, maker: Self.luna, reader: Self.reader),
                       RequestDestination(models: ["GPT-6 Luna"]))
    }

    func testAnImagesTranslationNamesTheModelThatReadsItFirst() {
        // Translated on this Mac, the image goes to the model that reads it.
        XCTAssertEqual(RequestDestination(.translate, maker: Self.here, reader: Self.reader),
                       RequestDestination(models: ["Claude Haiku 5.5"]))
        // Translated by a model that doesn't read images, it goes to both, the reader first.
        XCTAssertEqual(RequestDestination(.translate, maker: Self.luna, reader: Self.reader),
                       RequestDestination(models: ["Claude Haiku 5.5", "GPT-6 Luna"]))
        // One that reads images reads and translates it in one request.
        let sonnet = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Sonnet 5.5", isDefault: true,
                                         readsImages: true)
        XCTAssertEqual(RequestDestination(.translate, maker: sonnet, reader: Self.reader),
                       RequestDestination(models: ["Claude Sonnet 5.5"]))
        // Read on this Mac, or with this Mac chosen to translate it, the image stays here: only a translator is named.
        XCTAssertEqual(RequestDestination(.translate, maker: Self.luna, reader: Self.here),
                       RequestDestination(models: ["GPT-6 Luna"]))
        XCTAssertEqual(RequestDestination(.translate, maker: Self.here, reader: Self.reader, translatesHere: true),
                       RequestDestination())
        // A reader that can't be reached says why.
        var cantRead = Self.reader
        cantRead.help = "Choose which Anthropic model to use in Settings › AI."
        XCTAssertEqual(RequestDestination(.translate, maker: Self.here, reader: cantRead),
                       RequestDestination(unavailable: "Choose which Anthropic model to use in Settings › AI."))
        // A translator that can't ends the request before anything is read.
        var cantTranslate = Self.luna
        cantTranslate.help = Self.noKey
        XCTAssertEqual(RequestDestination(.translate, maker: cantTranslate, reader: Self.reader),
                       RequestDestination(models: ["GPT-6 Luna"], unavailable: Self.noKey))
    }

    func testTheEngineARequestGoesToIsNamedAsItsWithMenuOffersIt() {
        let options = [Self.here, Self.reader]
        var asked: [ProviderPreset.ID] = []
        let reason: (ProviderPreset.ID) -> String? = { provider in
            asked.append(provider)
            return Self.noKey
        }
        XCTAssertNil(RequestEngineOption.offered(nil, among: options, reason: reason))
        XCTAssertEqual(RequestEngineOption.offered(.cloud(.anthropic), among: options, reason: reason), Self.reader)
        XCTAssertEqual(RequestEngineOption.offered(.onThisMac, among: [], reason: reason), nil)
        XCTAssertEqual(asked, [], "Only one offered no more is asked why")
        // One offered no more, as a provider whose key went since it was chosen, is named by its provider, saying why.
        XCTAssertEqual(RequestEngineOption.offered(.cloud(.openAI), among: options, reason: reason),
                       RequestEngineOption(choice: .cloud(.openAI), title: "OpenAI", isDefault: false, help: Self.noKey))
        XCTAssertEqual(asked, [.openAI])
    }

    private func assertUnavailable(_ engines: RequestEngines, _ task: DerivedTextOperation, _ message: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try engines.engine(for: task).get(), file: file, line: line) { error in
            XCTAssertEqual(error as? GenerationError, GenerationError(kind: .modelUnavailable, message: message),
                           file: file, line: line)
        }
    }

    /// That `engine` reads no key, as Anthropic's changed since it was made.
    private func assertKeyChanged(_ engine: CloudEngine, file: StaticString = #filePath,
                                  line: UInt = #line) async {
        do {
            _ = try await engine.key()
            XCTFail("A key was read", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GenerationError,
                           GenerationError(kind: .keyChanged, message: "The Anthropic API key changed. Try again."),
                           file: file, line: line)
        }
    }
}
