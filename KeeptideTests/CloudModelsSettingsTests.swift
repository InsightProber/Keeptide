import AppKit
import SwiftUI
import XCTest
@testable import Keeptide

/// Settings' Cloud Models section: each provider's row and what its buttons open, listing again what is stale as the
/// section shows, and the Add and Edit sheets as VoiceOver reaches them. The keychain, the providers, the translator
/// and the clock are stand-ins, preferences a suite of each test's own, and the keys synthetic.
@MainActor
final class CloudModelsSettingsTests: XCTestCase {
    private let claudeKey = APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd")
    /// 2026-11-11, at noon in UTC.
    private let start = Date(timeIntervalSince1970: 1_794_355_200 + 12 * 60 * 60)
    private let haiku = RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true)
    private let sonnet = RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", readsImages: false)

    private struct Fixture {
        let keychain: KeychainStandIn
        let providers: ProvidersStandIn
        let clock: TestClock
        let connections: ProviderConnections
        let settings: CloudModelsSettings
    }

    /// The section, with no key kept. With `sendsRequests`, a request would go to a stand-in for the network, which
    /// nothing here sends.
    private func fixture(sendsRequests: Bool = false) throws -> Fixture {
        let suiteName = "CloudModelsSettingsTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let keychain = KeychainStandIn()
        let providers = ProvidersStandIn()
        let clock = TestClock(start)
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: keychain, now: { clock.now }),
                                              list: providers.list,
                                              requests: sendsRequests
                                                  ? ModelClient(protocolClasses: [StubService.self]) : nil,
                                              now: { clock.now })
        let choices = CloudModelPreferences(defaults: defaults, timeZone: TimeZone(identifier: "UTC")!)
        return Fixture(keychain: keychain, providers: providers, clock: clock, connections: connections,
                       settings: CloudModelsSettings(connections: connections, choices: choices, now: { clock.now }))
    }

    /// Keeps the Claude key with `models` listed now.
    private func keep(_ fixture: Fixture, listing models: [RemoteModel]) async throws {
        _ = try await fixture.connections.keep(ProviderListing(key: claudeKey, provider: .anthropic, models: models,
                                                               listed: fixture.clock.now))
    }

    // MARK: The section's model

    func testEachProvidersRowSaysHowItStandsAndWhetherItHasAKey() async throws {
        let fixture = try fixture()
        func summaries() -> [String] { fixture.settings.rows.map { fixture.settings.status(of: $0.provider).summary } }
        XCTAssertEqual(fixture.settings.rows.map(\.name), ["Anthropic", "OpenAI"])
        XCTAssertEqual(summaries(), ["Not Set Up", "Not Set Up"])
        XCTAssertEqual(fixture.settings.rows.map(\.hasKey), [false, false])

        try await keep(fixture, listing: [haiku, sonnet])
        fixture.clock.now = start.addingTimeInterval(5 * 60)

        let anthropic = try XCTUnwrap(fixture.settings.rows.first)
        XCTAssertEqual(anthropic.provider, .anthropic)
        XCTAssertEqual(fixture.settings.status(of: .anthropic),
                       ConnectionStatus(of: .anthropic, in: fixture.connections, now: fixture.clock.now))
        XCTAssertEqual(summaries().first, "Connected, 2 models, checked 5 minutes ago", "As it stands now")
        XCTAssertTrue(anthropic.hasKey)
        XCTAssertFalse(fixture.settings.rows[1].hasKey)
    }

    func testSetUpOpensTheAddSheetForItsProviderAndAddAPIKeyForAny() throws {
        let fixture = try fixture()

        let openAI = fixture.settings.addingKey(for: .openAI)
        let any = fixture.settings.addingKey()

        XCTAssertEqual(openAI.provider, .openAI)
        XCTAssertFalse(openAI.providerIsGuessed, "Chosen, as its row was")
        XCTAssertNil(openAI.replacing)
        XCTAssertNil(any.provider, "Told from the key, once pasted")
        XCTAssertNil(any.replacing)
    }

    func testEditOpensTheEditSheetForItsProvidersKey() async throws {
        let fixture = try fixture()
        _ = try await fixture.connections.keep(claudeKey, for: .anthropic)

        let editor = fixture.settings.editing(.anthropic)

        XCTAssertEqual(editor.provider, .anthropic)
        XCTAssertEqual(editor.key, "••••AbCd")
        XCTAssertEqual(fixture.settings.editing(.openAI).provider, .openAI)
    }

    func testOpeningTheSectionListsAgainOnlyWhatIsADayOld() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        fixture.clock.now = start.addingTimeInterval(60 * 60)

        await fixture.settings.refreshStale()

        XCTAssertTrue(fixture.providers.asked.isEmpty, "Listed an hour ago")
        fixture.clock.now = start.addingTimeInterval(24 * 60 * 60)
        await fixture.settings.refreshStale()
        XCTAssertEqual(fixture.providers.asked.map(\.key), [claudeKey.value])
        XCTAssertEqual(fixture.connections.listed[.anthropic]?.models, [haiku, sonnet])
    }

    // MARK: Engines

    func testATaskOffersOnlyThisMacUntilAProviderHasAKey() throws {
        let fixture = try fixture()
        let thisMac = CloudModelsSettings.EngineOption(choice: .onThisMac, title: "On This Mac", isEnabled: true)

        XCTAssertEqual(fixture.settings.engines(for: .translate), [thisMac])
        XCTAssertEqual(fixture.settings.engines(for: .extractText), [thisMac])
        XCTAssertEqual(fixture.settings.engine(for: .translate), thisMac)
        XCTAssertNil(fixture.settings.engineMenu(for: .translate), "The row names this Mac, as before")
    }

    func testEachProviderWithAKeyIsOfferedWithTheModelItWouldUse() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku, sonnet])
        fixture.settings.choices.setModel(sonnet.id, for: .translate, from: .anthropic)
        fixture.settings.choices.setModel(haiku.id, for: .extractText, from: .anthropic)

        let translation = fixture.settings.engines(for: .translate)
        XCTAssertEqual(translation.map(\.choice), [.onThisMac, .cloud(.anthropic)], "This Mac first; no key, no OpenAI")
        XCTAssertEqual(translation.last?.title, "Anthropic – Claude Sonnet 5.5")
        XCTAssertEqual(translation.last?.isEnabled, true)
        let recognition = try XCTUnwrap(fixture.settings.engines(for: .extractText).last)
        XCTAssertEqual(recognition.title, "Anthropic – Claude Haiku 5.5", "Not said to be the one recommended")
        XCTAssertTrue(recognition.isEnabled)
        XCTAssertNil(recognition.help)
        let menu = try XCTUnwrap(fixture.settings.engineMenu(for: .translate))
        XCTAssertEqual(menu.options, translation)
        XCTAssertEqual(menu.current.choice, .onThisMac)
    }

    func testAModelThatCantDoTheTaskIsNamedWithWhyAndWhatToDo() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku, sonnet])
        fixture.settings.choices.setModel(sonnet.id, for: .extractText, from: .anthropic)

        let recognition = try XCTUnwrap(fixture.settings.engines(for: .extractText).last)

        XCTAssertEqual(recognition.title, "Anthropic – Claude Sonnet 5.5 (Can't read images)")
        XCTAssertFalse(recognition.isEnabled)
        XCTAssertEqual(recognition.help,
                       "Choose another of Anthropic's models for text recognition with Edit… under Cloud Models.")
    }

    func testAKeyWithAProblemIsSaidBesideItsEngine() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku, sonnet])
        fixture.settings.choices.setModel(haiku.id, for: .translate, from: .anthropic)
        fixture.keychain.answer(errSecItemNotFound, to: .copy)

        await fixture.connections.refresh(.anthropic)

        let translation = try XCTUnwrap(fixture.settings.engines(for: .translate).last)
        XCTAssertEqual(translation.title, "Anthropic – Claude Haiku 5.5 (Key missing)", "As the provider's row says")
        XCTAssertTrue(translation.isEnabled, "As its default toggle allows")
        fixture.settings.choices.setModel(sonnet.id, for: .extractText, from: .anthropic)
        XCTAssertEqual(fixture.settings.engines(for: .extractText).last?.title,
                       "Anthropic – Claude Sonnet 5.5 (Can't read images, key missing)", "Among the model's notes")
    }

    func testWhileAKeyIsCheckedAgainItsEngineSaysNothingOfIt() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.settings.choices.setModel(haiku.id, for: .translate, from: .anthropic)
        fixture.providers.answer(.anthropic, with: .failure(
            GenerationError(kind: .keyRejected, message: "Anthropic didn't accept your API key.")
        ))
        await fixture.connections.refresh(.anthropic)
        let listing = Signal()
        let release = Signal()
        fixture.providers.whileListing {
            listing.give()
            _ = await release.wait()
        }
        defer { release.give() }

        let checking = Task { await fixture.connections.refresh(.anthropic) }
        let asked = await listing.wait()

        XCTAssertTrue(asked)
        XCTAssertEqual(fixture.settings.status(of: .anthropic).summary, "Checking…")
        XCTAssertEqual(fixture.settings.engines(for: .translate).last?.title, "Anthropic – Claude Haiku 5.5",
                       "As its row says it is being checked, not what went wrong before")
        release.give()
        await checking.value
        XCTAssertEqual(fixture.settings.engines(for: .translate).last?.title,
                       "Anthropic – Claude Haiku 5.5 (Key rejected)")
    }

    func testAKeyTheProviderRejectsIsSaidBesideItsEngine() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.settings.choices.setModel(haiku.id, for: .translate, from: .anthropic)
        fixture.providers.answer(.anthropic, with: .failure(
            GenerationError(kind: .keyRejected, message: "Anthropic didn't accept your API key.")
        ))

        await fixture.connections.refresh(.anthropic)

        XCTAssertEqual(fixture.settings.status(of: .anthropic).summary, "Key Rejected")
        XCTAssertEqual(fixture.settings.engines(for: .translate).last?.title,
                       "Anthropic – Claude Haiku 5.5 (Key rejected)")
        fixture.providers.answer(.anthropic, with: .failure(GenerationError(kind: .network, message: "Offline.")))
        await fixture.connections.refresh(.anthropic)
        XCTAssertEqual(fixture.settings.engines(for: .translate).last?.title, "Anthropic – Claude Haiku 5.5",
                       "Not reaching the provider says nothing of the key")
    }

    func testAProviderWithoutAModelTheTaskCanUseIsOfferedButCantBeChosen() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [sonnet])
        fixture.settings.choices.setModel("claude-gone", for: .translate, from: .anthropic)

        let translation = try XCTUnwrap(fixture.settings.engines(for: .translate).last)
        XCTAssertEqual(translation.title, "Anthropic – claude-gone (No longer available)")
        XCTAssertFalse(translation.isEnabled)
        let recognition = try XCTUnwrap(fixture.settings.engines(for: .extractText).last)
        XCTAssertEqual(recognition.title, "Anthropic – No Model")
        XCTAssertFalse(recognition.isEnabled)
        XCTAssertEqual(recognition.help,
                       "Choose Anthropic's model for text recognition with Edit… under Cloud Models.")

        fixture.settings.setEngine(.cloud(.anthropic), for: .translate)
        fixture.settings.setEngine(.cloud(.anthropic), for: .extractText)
        XCTAssertEqual(fixture.settings.choices.engine(for: .translate), .onThisMac)
        XCTAssertEqual(fixture.settings.choices.engine(for: .extractText), .onThisMac)
    }

    func testChoosingAnEngineIsWhatTheProvidersDefaultToggleSays() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.settings.choices.setModel(haiku.id, for: .translate, from: .anthropic)

        fixture.settings.setEngine(.cloud(.anthropic), for: .translate)

        XCTAssertEqual(fixture.settings.choices.engine(for: .translate), .cloud(.anthropic))
        XCTAssertEqual(fixture.settings.engine(for: .translate).choice, .cloud(.anthropic))
        XCTAssertTrue(fixture.settings.editing(.anthropic).isDefault(for: .translate))
        fixture.settings.setEngine(.onThisMac, for: .translate)
        XCTAssertFalse(fixture.settings.editing(.anthropic).isDefault(for: .translate))
        XCTAssertEqual(fixture.settings.engine(for: .translate).title, "On This Mac")
    }

    func testAnEngineWhoseProviderHasNoKeyIsStillNamed() throws {
        let fixture = try fixture()
        // As a later version, or preferences restored without the keychain, may leave it.
        fixture.settings.choices.setEngine(.cloud(.openAI), for: .extractText)

        let engine = fixture.settings.engine(for: .extractText)
        XCTAssertEqual(engine, CloudModelsSettings.EngineOption(choice: .cloud(.openAI), title: "OpenAI – No Key",
                                                                 isEnabled: false,
                                                                 help: "Add an API key for OpenAI under Cloud Models."))
        XCTAssertEqual(fixture.settings.engines(for: .extractText).map(\.choice), [.onThisMac, .cloud(.openAI)])
        fixture.settings.setEngine(.onThisMac, for: .extractText)
        XCTAssertEqual(fixture.settings.choices.engine(for: .extractText), .onThisMac, "This Mac can always be chosen")
        XCTAssertEqual(fixture.settings.engines(for: .extractText).count, 1)
    }

    // MARK: Privacy and usage

    func testThisMonthSaysHowManyRequestsAndAboutWhatTheyCost() {
        func said(_ requests: Int, _ dollars: Double, unpriced: Int = 0) -> String {
            CloudModelsSettings.summary(of: CloudUsage(requests: requests, dollars: dollars, unpriced: unpriced))
        }
        XCTAssertEqual(CloudModelsSettings.summary(of: CloudUsage()), "No requests")
        XCTAssertEqual(said(84, 0.12), "84 requests, about $0.12 (estimate)")
        XCTAssertEqual(said(1, 0.004), "1 request, less than $0.01 (estimate)")
        XCTAssertEqual(said(1_180, 12.5), "1,180 requests, about $12.50 (estimate)")
        XCTAssertEqual(said(84, 0.12, unpriced: 4), "84 requests, about $0.12 for 80 of them (estimate)")
        XCTAssertEqual(said(3, 0, unpriced: 3), "3 requests, cost not known")
        XCTAssertEqual(said(5, 0), "5 requests, no cost (estimate)", "As from a model priced at nothing")
    }

    func testThisMonthIsCountedFromNothingAgainWithReset() throws {
        let fixture = try fixture()
        XCTAssertEqual(fixture.settings.usageSummary, "No requests")
        XCTAssertFalse(fixture.settings.hasUsage)
        fixture.settings.choices.record(cost: 0.25, at: fixture.clock.now)
        fixture.settings.choices.record(cost: nil, at: fixture.clock.now)

        XCTAssertEqual(fixture.settings.usageSummary, "2 requests, about $0.25 for 1 of them (estimate)")
        XCTAssertTrue(fixture.settings.hasUsage)
        fixture.clock.now = start.addingTimeInterval(31 * 24 * 60 * 60)
        XCTAssertEqual(fixture.settings.usageSummary, "No requests", "A new month")
        fixture.clock.now = start
        fixture.settings.resetUsage()
        XCTAssertEqual(fixture.settings.usageSummary, "No requests")
        XCTAssertFalse(fixture.settings.hasUsage)
    }

    func testResetAnswersAsksAgainBeforeAnythingIsSent() throws {
        let fixture = try fixture()
        XCTAssertFalse(fixture.settings.hasAnswers)
        fixture.settings.choices.remember(.text, to: .anthropic)
        XCTAssertTrue(fixture.settings.hasAnswers)
        XCTAssertFalse(fixture.settings.choices.needsAsking(before: .text, to: .anthropic))

        fixture.settings.resetAnswers()

        XCTAssertFalse(fixture.settings.hasAnswers)
        XCTAssertTrue(fixture.settings.choices.needsAsking(before: .text, to: .anthropic))
    }

    // MARK: Settings › AI

    func testTheAIPageShowsEachProvidersRowAndItsButtonsOpenTheirSheets() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let (hosting, window, status) = showAIPage(settingsModel(cloudModels: fixture.settings))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func identified(_ identifier: String) -> NSObject? { AccessibilityTree.identified(identifier, in: elements()) }
        let built = AccessibilityTree.waitUntil { identified("CloudProviderButton-anthropic") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertTrue(built, described)
        // Where the UI tests read a row's status.
        let rowStatus = try XCTUnwrap(identified("CloudProviderStatus-anthropic"), described)
        XCTAssertTrue(AccessibilityTree.reads("Connected, 1 model, checked now")(rowStatus), described)
        XCTAssertTrue(elements().contains(where: AccessibilityTree.reads("Not Set Up")), described)
        XCTAssertTrue(elements().contains(where: AccessibilityTree.reads(
            "clips are sent only when you ask quick access or the library")), described)
        let edit = try XCTUnwrap(identified("CloudProviderButton-anthropic"))
        let setUp = try XCTUnwrap(identified("CloudProviderButton-openai"))
        let add = try XCTUnwrap(identified("AddAPIKeyButton"))
        XCTAssertEqual(AccessibilityTree.name(of: edit), "Edit Anthropic API Key…", "The provider is named")
        XCTAssertEqual(AccessibilityTree.name(of: setUp), "Set Up OpenAI…")
        XCTAssertEqual(AccessibilityTree.name(of: add), "Add API Key…")

        AccessibilityTree.press(setUp)
        guard case .adding(let forOpenAI)? = fixture.settings.sheet else { return XCTFail("No Add sheet for OpenAI") }
        XCTAssertEqual(forOpenAI.provider, .openAI)
        fixture.settings.sheet = nil
        AccessibilityTree.press(edit)
        guard case .editing(let editor)? = fixture.settings.sheet else { return XCTFail("No Edit sheet") }
        XCTAssertEqual(editor.provider, .anthropic)
        fixture.settings.sheet = nil
        AccessibilityTree.press(add)
        guard case .adding(let forAny)? = fixture.settings.sheet else { return XCTFail("No Add sheet") }
        XCTAssertNil(forAny.provider)
        fixture.settings.sheet = nil
        let prompts = try XCTUnwrap(identified("PromptsButton"), described)
        XCTAssertEqual(AccessibilityTree.name(of: prompts), "Prompts…")
        AccessibilityTree.press(prompts)
        guard case .prompts? = fixture.settings.sheet else { return XCTFail("No Prompts sheet") }
        fixture.settings.sheet = nil
    }

    func testARowSaysAtOnceThatItsKeyIsBeingCheckedAndThenWhenItWas() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.clock.now = start.addingTimeInterval(2 * 24 * 60 * 60)
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        let listing = Signal()
        let release = Signal()
        fixture.providers.whileListing {
            listing.give()
            _ = await release.wait()
        }
        let (hosting, window, status) = showAIPage(settingsModel(cloudModels: fixture.settings))
        defer {
            release.give()
            window.close()
        }
        func rowStatus() -> NSObject? {
            hosting.layoutSubtreeIfNeeded()
            return AccessibilityTree.identified("CloudProviderStatus-anthropic",
                                               in: AccessibilityTree.elements(in: hosting))
        }
        func rowReads(_ text: String) -> Bool { rowStatus().map(AccessibilityTree.reads(text)) == true }
        let built = AccessibilityTree.waitUntil { rowStatus() != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        // The page lists the day-old list again as it shows; the list is held until the test lets it go.
        let asked = await listing.wait()
        XCTAssertTrue(asked)

        try await SearchTestSupport.waitUntil { rowReads("Checking…") }
        release.give()

        try await SearchTestSupport.waitUntil { rowReads("Connected, 2 models, checked now") }
    }

    func testTheAIPageOffersEachTasksEnginesOnceAProviderHasAKey() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.settings.choices.setModel(haiku.id, for: .translate, from: .anthropic)
        fixture.settings.choices.setEngine(.cloud(.anthropic), for: .translate)
        let (hosting, window, status) = showAIPage(settingsModel(cloudModels: fixture.settings))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func identified(_ identifier: String) -> NSObject? { AccessibilityTree.identified(identifier, in: elements()) }
        func value(of element: NSObject) -> String? {
            AccessibilityTree.attribute(of: element, "accessibilityValue") as? String
        }
        let built = AccessibilityTree.waitUntil { identified("EngineMenu-translate") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        let translation = try XCTUnwrap(identified("EngineMenu-translate"), described)
        XCTAssertEqual(AccessibilityTree.role(of: translation), .menuButton, "As the UI test finds it")
        XCTAssertEqual(AccessibilityTree.name(of: translation), "Translation engine", described)
        XCTAssertEqual(value(of: translation), "Anthropic – Claude Haiku 5.5", described)
        let recognition = try XCTUnwrap(identified("EngineMenu-extractText"), described)
        XCTAssertEqual(AccessibilityTree.name(of: recognition), "Text recognition engine", described)
        XCTAssertEqual(value(of: recognition), "On This Mac", described)
        XCTAssertTrue(elements().contains(where: AccessibilityTree.reads(
            "Quick access and the library send the text you ask them to translate to this model")),
                      "What goes to the cloud engine is said: \(described)")
        XCTAssertFalse(elements().contains(where: AccessibilityTree.reads(
            "Quick access and the library send the images you ask them to read to this model")))
        XCTAssertNil(identified("TranslationEngine"), "The menu takes the place of the row that only names this Mac")
    }

    func testWithACloudModelForTranslationTheAIPageSaysAutomaticTranslationStaysOnThisMac() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.settings.choices.setModel(haiku.id, for: .translate, from: .anthropic)
        fixture.settings.choices.setModel(haiku.id, for: .extractText, from: .anthropic)
        // Text recognition's engine has no part in it.
        fixture.settings.choices.setEngine(.cloud(.anthropic), for: .extractText)
        let model = settingsModel(cloudModels: fixture.settings)
        let (hosting, window, status) = showAIPage(model)
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func identified(_ identifier: String) -> NSObject? { AccessibilityTree.identified(identifier, in: elements()) }
        func translationEngine() -> String? {
            identified("EngineMenu-translate")
                .flatMap { AccessibilityTree.attribute(of: $0, "accessibilityValue") as? String }
        }
        func translatesAutomatically() -> Int? {
            (identified("TranslateAutomaticallyToggle")?.value(forKey: "accessibilityValue") as? NSNumber)?.intValue
        }
        let staysHere = AccessibilityTree.reads(
            "Automatic translation runs on this Mac. Cloud models are used only when you ask.")
        let recognizedHere = AccessibilityTree.reads(
            "Quick access and the library send the images you ask them to read to this model")
        let built = AccessibilityTree.waitUntil { identified("EngineMenu-translate") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        XCTAssertTrue(elements().contains(where: recognizedHere),
                      "Recognition's cloud engine shows: \(describe(elements()))")
        XCTAssertFalse(elements().contains(where: staysHere), "Translation is this Mac's: \(describe(elements()))")

        fixture.settings.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertEqual(fixture.settings.choices.engine(for: .translate), .cloud(.anthropic))
        XCTAssertTrue(AccessibilityTree.waitUntil { elements().contains(where: staysHere) }, describe(elements()))

        // It is said whether Translate automatically is on or not.
        model.quickAccess.translatesAutomatically = true
        XCTAssertTrue(AccessibilityTree.waitUntil { translatesAutomatically() == 1 }, describe(elements()))
        XCTAssertTrue(elements().contains(where: staysHere), describe(elements()))

        // And while the engine is a provider whose key is gone.
        fixture.settings.choices.setEngine(.cloud(.openAI), for: .translate)
        XCTAssertTrue(AccessibilityTree.waitUntil { translationEngine() == "OpenAI – No Key" }, describe(elements()))
        XCTAssertTrue(elements().contains(where: staysHere), describe(elements()))

        fixture.settings.setEngine(.onThisMac, for: .translate)
        XCTAssertTrue(AccessibilityTree.waitUntil { translationEngine() == "On This Mac" }, describe(elements()))
        XCTAssertFalse(elements().contains(where: staysHere), describe(elements()))
        XCTAssertTrue(elements().contains(where: recognizedHere), describe(elements()))
    }

    func testThePromptsExamplesAreTheRequestsTheModelsChosenWouldBeSent() async throws {
        let fixture = try fixture(sendsRequests: true)
        try await keep(fixture, listing: [haiku, sonnet])
        XCTAssertEqual(fixture.settings.prompts().example(for: .translation).destination, .onThisMac)

        fixture.settings.choices.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(fixture.settings.choices.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        let editor = fixture.settings.prompts(keepsLineBreaks: false)

        // The translation's example is what its engine would send for the same clip.
        let engines = RequestEngines(preferences: fixture.settings.choices, connections: fixture.connections,
                                     languages: { [] }, now: { fixture.clock.now })
        let engine = try XCTUnwrap(try engines.engine(for: .translate).get())
        let preferred = Locale.preferredLanguages.map { Locale.Language(identifier: $0) }
        let (languages, text) = PromptsEditor.exampleLanguages(target: nil, preferred: preferred)
        XCTAssertEqual(editor.example(for: .translation), PromptsEditor.Example(
            engine.requests.translation(of: text, from: languages.source, to: languages.target)))
        XCTAssertEqual(editor.example(for: .textRecognition).destination, .onThisMac,
                       "Text recognition is still done on this Mac")
        XCTAssertTrue(editor.example(for: .textRecognition).instructions.hasSuffix(CloudRequests.joiningLines),
                      "Laid out as the page says")
        XCTAssertNil(editor.imageTranslationExample, "The image is read on this Mac, and only its text translated")

        // A cloud model chosen to read images, but not yet which: the example says so, and an image's translation
        // would go to the translator, which reads images, in one request.
        fixture.settings.choices.setEngine(.cloud(.anthropic), for: .extractText)
        let unchosen = fixture.settings.prompts()
        XCTAssertEqual(unchosen.example(for: .textRecognition).destination,
                       .unavailable("Choose which Anthropic model to use in Settings › AI."))
        XCTAssertNotNil(unchosen.imageTranslationExample)
    }

    func testThePromptsExamplesTranslateIntoTheLanguageThePageTranslatesInto() async throws {
        let fixture = try fixture()
        let model = settingsModel(cloudModels: fixture.settings, fixedTarget: "ja", keepsLineBreaks: false)
        let (hosting, window, status) = showAIPage(model)
        defer { window.close() }
        try await SearchTestSupport.waitUntil { model.ai.target?.code == "ja" }
        func identified(_ identifier: String) -> NSObject? {
            AccessibilityTree.identified(identifier, in: AccessibilityTree.elements(in: hosting))
        }
        // Once the page shows the language it translates into, its Prompts… has it too.
        let shown = AccessibilityTree.waitUntil {
            AccessibilityTree.elements(in: hosting).contains(where: AccessibilityTree.reads("Into Japanese"))
        }
        if !shown, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        XCTAssertTrue(shown)

        AccessibilityTree.press(try XCTUnwrap(identified("PromptsButton")))

        guard case .prompts(let editor)? = fixture.settings.sheet else { return XCTFail("No Prompts sheet") }
        editor.drafts[.translation] = "Into {target_language}."
        XCTAssertTrue(editor.example(for: .translation).instructions.hasPrefix("Into Japanese."),
                      editor.example(for: .translation).instructions)
        // And it lays out the text in an image as the page's Line breaks says.
        XCTAssertTrue(editor.example(for: .textRecognition).instructions.hasSuffix(CloudRequests.joiningLines),
                      editor.example(for: .textRecognition).instructions)
        fixture.settings.sheet = nil
    }

    func testWithoutAKeyTheAIPageNamesThisMacAsEachTasksEngine() throws {
        let fixture = try fixture()
        let (hosting, window, status) = showAIPage(settingsModel(cloudModels: fixture.settings))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func identified(_ identifier: String) -> NSObject? { AccessibilityTree.identified(identifier, in: elements()) }
        let built = AccessibilityTree.waitUntil { identified("TranslationEngine") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertEqual(identified("TranslationEngine").map(AccessibilityTree.reads("Translation engine, On This Mac")),
                       true, described)
        XCTAssertEqual(identified("TextRecognitionEngine").map(AccessibilityTree.reads("engine, On This Mac")), true,
                       described)
        XCTAssertNil(identified("EngineMenu-translate"), described)
    }

    func testTheAIPageSaysWhenItWouldAskAndWhatRequestsCost() async throws {
        let fixture = try fixture()
        fixture.settings.choices.record(cost: 0.12, at: fixture.clock.now)
        let (hosting, window, status) = showAIPage(settingsModel(cloudModels: fixture.settings))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func identified(_ identifier: String) -> NSObject? { AccessibilityTree.identified(identifier, in: elements()) }
        let built = AccessibilityTree.waitUntil { identified("AskBeforeSendingPicker") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        let asking = try XCTUnwrap(identified("AskBeforeSendingPicker"), described)
        XCTAssertEqual(AccessibilityTree.name(of: asking), "Ask before sending to a cloud model", described)
        XCTAssertEqual(AccessibilityTree.attribute(of: asking, "accessibilityValue") as? String,
                       "First Time for Each Provider", described)
        XCTAssertFalse(AccessibilityTree.isEnabled(try XCTUnwrap(identified("ResetAnswersButton"), described)),
                       "No answers to forget")
        let usage = try XCTUnwrap(identified("CloudUsageSummary"), described)
        XCTAssertTrue(AccessibilityTree.reads("1 request, about $0.12 (estimate)")(usage), described)
        let reset = try XCTUnwrap(identified("ResetUsageButton"), described)
        XCTAssertEqual(AccessibilityTree.name(of: reset), "Reset This Month's Count", described)
        XCTAssertEqual(AccessibilityTree.attribute(of: reset, "accessibilityHelp") as? String,
                       "Counts this month from nothing. Your provider's bill isn't affected.", described)
        XCTAssertTrue(elements().contains(where: AccessibilityTree.reads(
            "before quick access or the library sends a clip to a cloud model, and counts each request a model "
                + "answers")),
                      "What is asked and counted is said: \(described)")

        AccessibilityTree.press(reset)
        XCTAssertFalse(fixture.settings.hasUsage)
        // The page says so at once, though it reads the count only where it keeps it current each minute.
        XCTAssertTrue(AccessibilityTree.waitUntil {
            identified("CloudUsageSummary").map(AccessibilityTree.reads("No requests")) == true
                && identified("ResetUsageButton").map(AccessibilityTree.isEnabled) == false
        }, describe(elements()))
        fixture.settings.choices.askBeforeSending = .everyTime
        XCTAssertTrue(AccessibilityTree.waitUntil {
            identified("AskBeforeSendingPicker").flatMap {
                AccessibilityTree.attribute(of: $0, "accessibilityValue") as? String
            } == "Every Time"
        })
    }

    func testAPageWithoutCloudModelsShowsNoSection() throws {
        let (hosting, window, status) = showAIPage(settingsModel(cloudModels: nil))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        let built = AccessibilityTree.waitUntil { elements().contains(where: AccessibilityTree.reads("Translate to")) }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }

        XCTAssertTrue(built)
        XCTAssertNil(AccessibilityTree.identified("AddAPIKeyButton", in: elements()))
    }

    func testTheSettingsWindowListsAgainWhatIsADayOldAsItOpensAgainOnTheAIPage() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let model = settingsModel(cloudModels: fixture.settings)
        model.selectedTab = .ai
        let controller = SettingsWindowController(model: model, setActivationPolicy: { _ in })
        defer { controller.window?.close() }
        controller.show()
        // What opening the window and showing the page start runs before the clock moves on.
        try await Task.sleep(for: .milliseconds(300))
        controller.window?.close()
        XCTAssertTrue(fixture.providers.asked.isEmpty, "The list was new as the window opened")
        fixture.clock.now = start.addingTimeInterval(2 * 24 * 60 * 60)

        controller.show()

        // Opened again on the page it was closed on, a list two days old by now is listed again, once.
        try await SearchTestSupport.waitUntil { !fixture.providers.asked.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(fixture.providers.asked.count, 1)
    }

    func testTheSettingsWindowListsAgainWhatIsADayOldOnlyAsTheAIPageShows() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.clock.now = start.addingTimeInterval(2 * 24 * 60 * 60)
        let model = settingsModel(cloudModels: fixture.settings)
        model.selectedTab = .general
        let controller = SettingsWindowController(model: model, setActivationPolicy: { _ in })
        defer { controller.window?.close() }

        controller.show()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(fixture.providers.asked.isEmpty, "Not while another page shows")
        model.selectedTab = .ai

        // Chosen while the window shows, the AI page lists a list two days old again.
        try await SearchTestSupport.waitUntil { fixture.providers.asked.count == 1 }
    }

    // MARK: The sheets

    func testTheAddSheetTakesNoChangeAndCantBeCancelledWhileTheKeyIsKept() async throws {
        let fixture = try fixture()
        fixture.providers.answer(.anthropic, with: .success([haiku]))
        let setup = fixture.settings.addingKey()
        setup.pasted = claudeKey.value
        await setup.connectionSettled()
        let adding = Signal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.keychain.whileAdding {
            adding.give()
            release.wait()
        }
        let saving = Task { await setup.save() }
        let held = await adding.wait()
        XCTAssertTrue(held)

        let (hosting, window, status) = AccessibilityTree.host(AddAPIKeySheet(model: setup),
                                                                size: NSSize(width: 480, height: 520))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func identified(_ identifier: String) -> NSObject? { AccessibilityTree.identified(identifier, in: elements()) }
        let built = AccessibilityTree.waitUntil { identified("AddAPIKeyCancelButton") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertTrue(built, described)
        XCTAssertFalse(AccessibilityTree.isEnabled(try XCTUnwrap(identified("AddAPIKeyCancelButton"))), described)
        XCTAssertFalse(AccessibilityTree.isEnabled(try XCTUnwrap(identified("APIKeyField"))), described)
        XCTAssertFalse(AccessibilityTree.isEnabled(try XCTUnwrap(identified("ProviderPicker"))), described)
        let toggle = try XCTUnwrap(identified("AddAPIKeyDefaultToggle-translate"), described)
        XCTAssertFalse(AccessibilityTree.isEnabled(toggle), "Nor the Models section: \(described)")
        XCTAssertTrue(elements().contains(where: AccessibilityTree.reads("Saving…")), described)
        // Where the UI tests read how connecting went.
        let connection = try XCTUnwrap(identified("ConnectionStatus"), described)
        XCTAssertTrue(AccessibilityTree.reads("Connected. 1 model available.")(connection), described)
        release.signal()
        let kept = await saving.value
        XCTAssertTrue(kept)
        XCTAssertTrue(AccessibilityTree.waitUntil {
            identified("AddAPIKeyCancelButton").map(AccessibilityTree.isEnabled) == true
        }, "Once the key is kept")
    }

    func testTheAddSheetShowsAndChangesEachTasksOwnChoice() async throws {
        let fixture = try fixture()
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        let setup = fixture.settings.addingKey()
        setup.pasted = claudeKey.value
        await setup.connectionSettled()
        setup.translationModel = sonnet.id
        setup.textRecognitionModel = haiku.id
        setup.useForTranslation = true
        setup.useForTextRecognition = false
        let (adding, window, status) = AccessibilityTree.host(AddAPIKeySheet(model: setup),
                                                              size: NSSize(width: 480, height: 600))
        defer { window.close() }
        func identified(_ identifier: String) -> NSObject? {
            AccessibilityTree.identified(identifier, in: AccessibilityTree.elements(in: adding))
        }
        func value(_ identifier: String) -> String? {
            identified(identifier).flatMap { AccessibilityTree.attribute(of: $0, "accessibilityValue") }.map { "\($0)" }
        }
        let built = AccessibilityTree.waitUntil { identified("AddAPIKeyDefaultToggle-extractText") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(AccessibilityTree.elements(in: adding))

        XCTAssertEqual(value("AddAPIKeyModelMenu-translate")?.contains("Sonnet"), true, described)
        XCTAssertEqual(value("AddAPIKeyModelMenu-extractText")?.contains("Haiku"), true, described)
        XCTAssertEqual(value("AddAPIKeyDefaultToggle-translate"), "1", described)
        XCTAssertEqual(value("AddAPIKeyDefaultToggle-extractText"), "0", described)
        AccessibilityTree.press(try XCTUnwrap(identified("AddAPIKeyDefaultToggle-extractText"), described))

        XCTAssertTrue(AccessibilityTree.waitUntil { setup.useForTextRecognition })
        XCTAssertTrue(setup.useForTranslation, "Each toggle changes its own task")
        XCTAssertEqual(setup.translationModel, sonnet.id)
    }

    func testClosingTheAddSheetLetsAConnectionUnderWayGo() async throws {
        let fixture = try fixture()
        let listing = Signal()
        fixture.providers.whileListing {
            listing.give()
            try? await Task.sleep(for: .seconds(30))
        }
        let setup = fixture.settings.addingKey()
        let (_, window, _) = AccessibilityTree.host(AddAPIKeySheet(model: setup), size: NSSize(width: 480, height: 520))
        defer { window.close() }
        setup.pasted = claudeKey.value
        let asked = await listing.wait()
        XCTAssertTrue(asked)
        XCTAssertEqual(setup.connection, .connecting)

        window.contentView = nil

        try await SearchTestSupport.waitUntil { setup.connection == .idle }
        await setup.connectionSettled()
        XCTAssertEqual(setup.connection, .idle, "What the provider answers after the sheet closed changes nothing")
    }

    func testEscapeClosesTheEditSheetWhateverHasFocus() async throws {
        let fixture = try fixture()
        _ = try await fixture.connections.keep(claudeKey, for: .anthropic)
        let window = try showPage(of: fixture)
        defer { close(window) }
        fixture.settings.showEditing(.anthropic)
        try await SearchTestSupport.waitUntil { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)

        try pressEscape(in: sheet)

        try await SearchTestSupport.waitUntil { fixture.settings.sheet == nil }
    }

    func testThePromptsSheetKeepsWhatIsWrittenOnlyWithDone() async throws {
        let fixture = try fixture()
        let window = try showPage(of: fixture)
        defer { close(window) }

        fixture.settings.showPrompts(translatingInto: nil, keepsLineBreaks: true)
        try await SearchTestSupport.waitUntil { window.attachedSheet != nil }
        guard case .prompts(let discarded)? = fixture.settings.sheet else { return XCTFail("No Prompts sheet") }
        discarded.drafts[.translation] = "Into {target_language}."
        try pressEscape(in: try XCTUnwrap(window.attachedSheet))
        try await SearchTestSupport.waitUntil { fixture.settings.sheet == nil && window.attachedSheet == nil }
        XCTAssertTrue(fixture.settings.choices.prompts.usesDefault(for: .translation), "Escape is Cancel")

        fixture.settings.showPrompts(translatingInto: nil, keepsLineBreaks: true)
        try await SearchTestSupport.waitUntil { window.attachedSheet != nil }
        guard case .prompts(let kept)? = fixture.settings.sheet else { return XCTFail("No Prompts sheet") }
        kept.drafts[.translation] = "Into {target_language}."
        let sheet = try XCTUnwrap(window.attachedSheet)
        let done = try XCTUnwrap(AccessibilityTree.identified("PromptsDoneButton",
                                                              in: AccessibilityTree.elements(in: sheet.contentView!)))
        AccessibilityTree.press(done)

        try await SearchTestSupport.waitUntil { fixture.settings.sheet == nil }
        XCTAssertEqual(fixture.settings.choices.prompts.prompt(for: .translation), "Into {target_language}.")
    }

    func testCommandReturnIsDoneInThePromptsSheet() async throws {
        let fixture = try fixture()
        let window = try showPage(of: fixture)
        defer { close(window) }
        fixture.settings.showPrompts(translatingInto: nil, keepsLineBreaks: true)
        try await SearchTestSupport.waitUntil { window.attachedSheet != nil }
        guard case .prompts(let editor)? = fixture.settings.sheet else { return XCTFail("No Prompts sheet") }
        editor.drafts[.textRecognition] = "Read every word."

        try press("\r", keyCode: 36, modifiers: .command, in: try XCTUnwrap(window.attachedSheet))

        try await SearchTestSupport.waitUntil { fixture.settings.sheet == nil }
        XCTAssertEqual(fixture.settings.choices.prompts.prompt(for: .textRecognition), "Read every word.")
    }

    func testEscapeClosesTheExampleRequestAndNotThePromptsSheet() async throws {
        let fixture = try fixture()
        let window = try showPage(of: fixture)
        defer { close(window) }
        fixture.settings.showPrompts(translatingInto: nil, keepsLineBreaks: true)
        try await SearchTestSupport.waitUntil { window.attachedSheet != nil }
        guard case .prompts(let editor)? = fixture.settings.sheet else { return XCTFail("No Prompts sheet") }
        let prompts = try XCTUnwrap(window.attachedSheet)
        editor.showsExample = true
        try await SearchTestSupport.waitUntil { prompts.attachedSheet != nil }

        try pressEscape(in: try XCTUnwrap(prompts.attachedSheet))

        try await SearchTestSupport.waitUntil { !editor.showsExample }
        XCTAssertNotNil(fixture.settings.sheet, "The Prompts sheet stays")
    }

    func testTheSheetsSayWhyAChoiceCantBeMadeYet() async throws {
        let fixture = try fixture()
        // A key whose provider lists no models, so that there's none to choose for either task.
        fixture.providers.answer(.anthropic, with: .success([]))
        let setup = fixture.settings.addingKey()
        setup.pasted = claudeKey.value
        await setup.connectionSettled()
        setup.useForTranslation = true
        setup.useForTextRecognition = true
        let (adding, addingWindow, status) = AccessibilityTree.host(AddAPIKeySheet(model: setup),
                                                                    size: NSSize(width: 480, height: 600))
        defer { addingWindow.close() }
        let built = AccessibilityTree.waitUntil {
            AccessibilityTree.elements(in: adding).contains(where: AccessibilityTree.reads("Text Recognition"))
        }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let addingElements = AccessibilityTree.elements(in: adding)

        let firstChoose = AccessibilityTree.reads("Choose a model for text recognition first.")
        let notSentYet = AccessibilityTree.reads("asking first as Privacy & Usage says")
        XCTAssertTrue(addingElements.contains(where: firstChoose), describe(addingElements))
        XCTAssertTrue(addingElements.contains(where: AccessibilityTree.reads("Choose a model for translation first.")),
                      describe(addingElements))
        XCTAssertTrue(addingElements.contains(where: notSentYet), "What goes to the models, and when, is said")
        try await keep(fixture, listing: [haiku])
        fixture.settings.choices.setModel("claude-gone", for: .translate, from: .anthropic)
        let editor = fixture.settings.editing(.anthropic)
        let (editing, editingWindow, _) = AccessibilityTree.host(EditAPIKeySheet(model: editor),
                                                                 size: NSSize(width: 480, height: 640))
        defer { editingWindow.close() }
        XCTAssertTrue(AccessibilityTree.waitUntil {
            AccessibilityTree.elements(in: editing).contains(where: AccessibilityTree.reads("Choose another model"))
        })
        let editingElements = AccessibilityTree.elements(in: editing)
        let described = describe(editingElements)
        XCTAssertTrue(editingElements.contains(where: AccessibilityTree.reads("Choose another model for translation.")),
                      described)
        XCTAssertTrue(editingElements.contains(where: firstChoose), described)
        XCTAssertTrue(editingElements.contains(where: notSentYet), described)
        let key = try XCTUnwrap(AccessibilityTree.identified("EditedAPIKey", in: editingElements), described)
        XCTAssertTrue(AccessibilityTree.reads("API key ending in AbCd, Added Nov 11, 2026")(key), described)
        let menu = try XCTUnwrap(AccessibilityTree.identified("EditAPIKeyModelMenu-translate", in: editingElements),
                                 described)
        XCTAssertEqual(AccessibilityTree.name(of: menu), "Translation", "Named by its task, as its row is")
        XCTAssertEqual(AccessibilityTree.attribute(of: menu, "accessibilityValue") as? String,
                       "claude-gone (No longer available)", "With the model chosen as its value")
    }

    // MARK: Helpers

    /// A page with the section's sheets, in a window on screen, where its sheets show.
    private func showPage(of fixture: Fixture) throws -> NSWindow {
        let page = Color.clear.frame(width: 600, height: 400).cloudModelsPage(fixture.settings)
        let (_, window, _) = AccessibilityTree.host(page, size: NSSize(width: 600, height: 400))
        window.orderFront(nil)
        return window
    }

    /// Closes `window`, ending its sheets first: a sheet left up by a failure would keep it from closing for the tests
    /// after.
    private func close(_ window: NSWindow) {
        if let sheet = window.attachedSheet {
            if let nested = sheet.attachedSheet { sheet.endSheet(nested) }
            window.endSheet(sheet)
        }
        window.close()
    }

    /// Gives `window` Escape with nothing focused, as the app gives a key to its key window.
    private func pressEscape(in window: NSWindow) throws {
        try press("\u{1b}", keyCode: 53, in: window)
    }

    /// Gives `window` a key with nothing focused, as the app gives a key to its key window: as a key equivalent first,
    /// then to what has focus.
    private func press(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                       in window: NSWindow) throws {
        window.makeFirstResponder(nil)
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ))
        if !window.performKeyEquivalent(with: key) { window.sendEvent(key) }
    }

    private func describe(_ elements: [NSObject]) -> String {
        elements.map {
            let role = AccessibilityTree.role(of: $0)?.rawValue ?? "?"
            let value = AccessibilityTree.attribute(of: $0, "accessibilityValue") ?? ""
            return "\(role) \(AccessibilityTree.name(of: $0) ?? "") \(value)"
        }.joined(separator: "; ")
    }

    /// Settings with `cloudModels`, its other parts in a suite of the test's own, and Translation, the Mac's languages
    /// and Apple Intelligence as the test says them…
    /// … and translations made in `fixedTarget`, when the test fixes one, which Translation then offers too.
    private func settingsModel(cloudModels: CloudModelsSettings?, fixedTarget: String? = nil,
                               keepsLineBreaks: Bool = true) -> SettingsModel {
        let suiteName = "CloudModelsSettingsTests.page.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(QuickAccessShortcut.disabled.rawValue, forKey: GlobalShortcutPreferences.selectionKey)
        let quickAccess = QuickAccessPreferences(defaults: defaults)
        quickAccess.fixedTranslationTarget = fixedTarget
        quickAccess.keepsLineBreaks = keepsLineBreaks
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US"] + (fixedTarget.map { [$0] } ?? []))
        return SettingsModel(
            quickAccess: quickAccess,
            capture: CapturePreferences(defaults: defaults),
            lifecycle: nil,
            shortcut: GlobalShortcutCoordinator(preferences: GlobalShortcutPreferences(defaults: defaults)),
            launchAtLogin: LaunchAtLoginModel(service: InertLaunchAtLoginService()),
            ai: AISettingsModel(preferences: quickAccess, translator: translator, appleIntelligence: { .turnedOff },
                                preferredLanguages: { ["en-US"] }, open: { _ in }),
            cloudModels: cloudModels
        )
    }

    /// Settings on its AI page in a window of its own, and whether accessibility answers the test host.
    private func showAIPage(_ model: SettingsModel) -> (NSHostingView<SettingsView>, NSWindow, AXError) {
        model.selectedTab = .ai
        return AccessibilityTree.host(SettingsView(model: model), size: NSSize(width: 600, height: 900))
    }
}
