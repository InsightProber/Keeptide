#if DEBUG
import CoreGraphics
import XCTest
@testable import Keeptide

/// The synthetic providers a Debug build's UI tests send a person's requests to, from connections kept in memory:
/// answered on this Mac as each provider streams its answers. The keys, text and images are synthetic, and nothing
/// leaves the Mac.
@MainActor
final class SyntheticModelServiceTests: XCTestCase {
    private let english = Locale.Language(identifier: "en")
    private let french = Locale.Language(identifier: "fr")
    private let claudeKey = APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd")
    private let openAIKey = APIKey("sk-proj-synthetic-key-for-tests-only-0123-WxYz")

    private struct Fixture {
        let engines: RequestEngines
        let preferences: CloudModelPreferences
        let connections: ProviderConnections
    }

    /// Request engines from connections kept in memory, with synthetic providers when `synthetic`.
    private func fixture(synthetic: Bool = true) throws -> Fixture {
        let suiteName = "SyntheticModelServiceTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        let connections = ProviderConnections(defaults: defaults,
                                              services: .inMemory(syntheticProviders: synthetic))
        let engines = RequestEngines(preferences: preferences, connections: connections,
                                     languages: { [Locale.Language(identifier: "fr")] },
                                     preferredLanguages: { ["en-US"] })
        return Fixture(engines: engines, preferences: preferences, connections: connections)
    }

    /// The engine for `task`, Claude Haiku 5.5 with `key` kept as Anthropic's: a synthetic key with the models the
    /// synthetic provider lists for it, as Settings keeps one, and any other key as it is.
    private func claude(_ fixture: Fixture, key: APIKey? = nil, for task: DerivedTextOperation = .translate)
        async throws -> CloudEngine {
        let key = key ?? claudeKey
        if key.value.contains("-synthetic-") {
            _ = try await fixture.connections.keep(try await fixture.connections.connect(key, to: .anthropic))
        } else {
            _ = try await fixture.connections.keep(key, for: .anthropic)
        }
        fixture.preferences.setEngine(.cloud(.anthropic), for: task)
        XCTAssertTrue(fixture.preferences.setModel("claude-haiku-5-5", for: task, from: .anthropic))
        return try XCTUnwrap(try fixture.engines.engine(for: task).get())
    }

    func testATextIsTranslatedOnThisMacAsAProviderStreamsATranslation() async throws {
        let fixture = try fixture()
        let engine = try await claude(fixture)

        let result = await collect(engine.translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertNil(result.error)
        XCTAssertEqual(Self.text(of: result.events), "Synthetic translation: Quarterly plan")
        XCTAssertGreaterThan(Self.deltas(in: result.events), 1, "Streamed in parts")
        XCTAssertTrue(result.events.contains { event in
            if case .started(let info) = event { return info.engine == "Claude Haiku 5.5" } else { return false }
        })
        XCTAssertEqual(result.events.last, .finished(.completed))
        await waitUntil("the request is counted") { fixture.preferences.usage(asOf: Date()).requests == 1 }
        XCTAssertGreaterThan(fixture.preferences.usage(asOf: Date()).dollars, 0, "Priced as the catalog prices it")
    }

    func testTheTextInAnImageIsReadOnThisMac() async throws {
        let fixture = try fixture()
        let engine = try await claude(fixture, for: .extractText)

        let result = await collect(engine.recognizeText(in: { Self.image() }, keepingLineBreaks: true))

        XCTAssertNil(result.error)
        XCTAssertEqual(Self.text(of: result.events), "Synthetic text in image")
        XCTAssertEqual(result.events.last, .finished(.completed))
    }

    func testAnImageIsReadAndTranslatedInOneRequestBetweenTheTags() async throws {
        let fixture = try fixture()
        let engine = try await claude(fixture)

        let result = await collect(engine.translateImage({ Self.image() }, to: french, keepingLineBreaks: true))

        XCTAssertNil(result.error)
        // Told apart as the coordinator tells the request's two parts apart.
        var answer = StreamAccumulator(taggedChannels: StreamAccumulator.TaggedChannels(
            [PromptTask.imageTextTag: .main, PromptTask.translationTag: .translation], fallback: .translation))
        result.events.forEach { answer.apply($0) }
        XCTAssertEqual(answer.text(.main), "Synthetic text in image")
        XCTAssertEqual(answer.text(.translation), "Synthetic translation: Synthetic text in image")
        XCTAssertEqual(answer.closedChannels, [.main, .translation])
        XCTAssertFalse(answer.separationFailed)
    }

    func testOpenAIsModelsAnswerAsOpenAIStreams() async throws {
        let fixture = try fixture()
        let listing = try await fixture.connections.connect(openAIKey, to: .openAI)
        _ = try await fixture.connections.keep(listing)
        for task in [DerivedTextOperation.translate, .extractText] {
            fixture.preferences.setEngine(.cloud(.openAI), for: task)
            XCTAssertTrue(fixture.preferences.setModel("gpt-6-luna", for: task, from: .openAI))
        }
        let engine = try XCTUnwrap(try fixture.engines.engine(for: .translate).get())
        let reader = try XCTUnwrap(try fixture.engines.engine(for: .extractText).get())

        let translated = await collect(engine.translate({ "Quarterly plan" }, from: english, to: french))
        let read = await collect(reader.recognizeText(in: { Self.image() }, keepingLineBreaks: true))

        XCTAssertNil(translated.error)
        XCTAssertEqual(Self.text(of: translated.events), "Synthetic translation: Quarterly plan")
        XCTAssertTrue(translated.events.contains { if case .started = $0 { true } else { false } })
        XCTAssertTrue(translated.events.contains { event in
            guard case .usage(let usage) = event else { return false }
            return (usage.inputTokens ?? 0) > 0 && (usage.outputTokens ?? 0) > 0
        }, "Usage as OpenAI reports it")
        XCTAssertEqual(translated.events.last, .finished(.completed))
        XCTAssertNil(read.error)
        XCTAssertEqual(Self.text(of: read.events), "Synthetic text in image")
    }

    func testAKeyTheProviderNoLongerTakesIsRejected() async throws {
        let fixture = try fixture()
        let engine = try await claude(fixture, key: APIKey("sk-ant-api03-synthetic-refused-key-AbCd"))

        let result = await collect(engine.translate({ "Quarterly plan" }, from: english, to: french))

        XCTAssertEqual(result.error as? GenerationError,
                       GenerationError(kind: .keyRejected, message: "Anthropic didn't accept your API key."))
        XCTAssertEqual(Self.text(of: result.events), "")
    }

    func testAnOfflineKeyOrOneThatIsntSyntheticReachesNoProvider() async throws {
        for key in [APIKey("sk-ant-api03-synthetic-offline-key-AbCd"),
                    APIKey("sk-ant-api03-plain-key-for-tests-only-AbCd")] {
            let engine = try await claude(try fixture(), key: key)

            let result = await collect(engine.translate({ "Quarterly plan" }, from: english, to: french))

            XCTAssertEqual(result.error as? GenerationError,
                           GenerationError(kind: .network, message: "Can't reach api.anthropic.com."), key.value)
            XCTAssertEqual(Self.text(of: result.events), "")
        }
    }

    func testAnAnswerThatHoldsSendsItsFirstTextAndThenWaitsUntilItIsStopped() async throws {
        let fixture = try fixture()
        let engine = try await claude(fixture, key: APIKey("sk-ant-api03-synthetic-holds-key-AbCd"))
        let source = engine.translate({ "Quarterly plan" }, from: english, to: french)
        let firstText = expectation(description: "the first text comes")
        let seen = Seen()

        let reading = Task {
            do {
                for try await event in source.events() {
                    seen.append(event)
                    if case .delta = event, seen.deltas == 1 { firstText.fulfill() }
                }
            } catch {}
        }
        await fulfillment(of: [firstText], timeout: 10)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(Self.text(of: seen.events), "Synthetic", "The rest is held")
        XCTAssertFalse(seen.events.contains(.finished(.completed)))
        reading.cancel()
        let stopped = expectation(description: "the request stops")
        Task {
            await reading.value
            stopped.fulfill()
        }
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertFalse(seen.events.contains(.finished(.completed)))
    }

    func testOnlyConnectionsWithSyntheticProvidersSendAPersonsRequests() async throws {
        let unreachable = try fixture(synthetic: false)
        _ = try await unreachable.connections.keep(claudeKey, for: .anthropic)
        unreachable.preferences.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(unreachable.preferences.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))

        XCTAssertThrowsError(try unreachable.engines.engine(for: .translate).get()) { error in
            XCTAssertEqual(error as? GenerationError,
                           GenerationError(kind: .network, message: "Can't reach api.anthropic.com."))
        }
        let synthetic = try await claude(try fixture())
        XCTAssertEqual(synthetic.model.id, "claude-haiku-5-5")
    }

    // MARK: Helpers

    /// The events a reader saw, as it saw them.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [GenerationEvent] = []

        var events: [GenerationEvent] { lock.withLock { seen } }
        var deltas: Int { lock.withLock { SyntheticModelServiceTests.deltas(in: seen) } }

        func append(_ event: GenerationEvent) {
            lock.withLock { seen.append(event) }
        }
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

    /// The text of the main channel, as the deltas wrote it.
    nonisolated private static func text(of events: [GenerationEvent]) -> String {
        events.reduce(into: "") { text, event in
            if case .delta(let delta, .main) = event { text += delta }
        }
    }

    nonisolated private static func deltas(in events: [GenerationEvent]) -> Int {
        events.filter { if case .delta = $0 { true } else { false } }.count
    }

    /// A small synthetic image, a plain colour.
    nonisolated private static func image() -> CGImage {
        let context = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        return context.makeImage()!
    }
}
#endif
