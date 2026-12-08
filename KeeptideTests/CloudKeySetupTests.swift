import Security
import XCTest
@testable import Keeptide

/// How Settings says where a provider's connection stands, and the Add API Key and Replace Key sheets: the key pasted
/// and checked, the provider told from it or chosen, when it is sent, what the provider says, and keeping it with what
/// was chosen. The keychain, the providers and the clock are stand-ins, preferences a suite of each test's own, and the
/// keys synthetic.
@MainActor
final class CloudKeySetupTests: XCTestCase {
    private let claudeKey = "sk-ant-api03-synthetic-key-for-tests-only-AbCd"
    private let newClaudeKey = "sk-ant-api03-another-synthetic-key-for-tests-EfGh"
    private let projectKey = "sk-proj-synthetic-key-for-tests-only-0123-WxYz"
    private let legacyKey = "sk-synthetic-legacy-key-for-tests-only-0123-Mnop"
    private let serviceKey = "sk-svcacct-synthetic-key-for-tests-only-0123-Qrst"
    /// 2026-11-11, at noon in UTC.
    private let start = Date(timeIntervalSince1970: 1_794_355_200 + 12 * 60 * 60)
    private let haiku = RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true)
    private let sonnet = RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", readsImages: false)
    private let opus = RemoteModel(id: "claude-opus-5-5", displayName: "Claude Opus 5.5", readsImages: true)
    private let luna = RemoteModel(id: "gpt-6-luna")
    private let rejected = GenerationError(kind: .keyRejected, message: "Anthropic didn't accept your API key.")

    private struct Fixture {
        let keychain: KeychainStandIn
        let providers: ProvidersStandIn
        let clock: TestClock
        let pauses: Pauses
        let connections: ProviderConnections
        let choices: CloudModelPreferences
    }

    private func fixture() throws -> Fixture {
        let suiteName = "CloudKeySetupTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let keychain = KeychainStandIn()
        let providers = ProvidersStandIn()
        let clock = TestClock(start)
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: keychain, now: { clock.now }),
                                              list: providers.list, now: { clock.now })
        return Fixture(keychain: keychain, providers: providers, clock: clock, pauses: Pauses(),
                       connections: connections,
                       choices: CloudModelPreferences(defaults: defaults, timeZone: TimeZone(identifier: "UTC")!))
    }

    private func setup(_ fixture: Fixture, replacing: ProviderPreset.ID? = nil) -> KeySetupModel {
        let clock = fixture.clock
        let pauses = fixture.pauses
        return KeySetupModel(connections: fixture.connections, preferences: fixture.choices, replacing: replacing,
                             now: { clock.now }, pause: { pauses.record($0) })
    }

    private func status(_ provider: ProviderPreset.ID, _ fixture: Fixture, at date: Date? = nil) -> ConnectionStatus {
        ConnectionStatus(of: provider, in: fixture.connections, now: date ?? start)
    }

    private func listing(_ key: String, _ provider: ProviderPreset.ID, _ models: [RemoteModel]) -> ProviderListing {
        ProviderListing(key: APIKey(key), provider: provider, models: models, listed: start)
    }

    /// The setup with `key` pasted, once connecting with it is over.
    private func connected(_ fixture: Fixture, _ key: String, replacing: ProviderPreset.ID? = nil) async
        -> KeySetupModel {
        let setup = setup(fixture, replacing: replacing)
        setup.pasted = key
        await setup.connectionSettled()
        return setup
    }

    // MARK: The row and the sheet

    func testAProvidersRowSaysWhetherItIsSetUpAndWhatItListedWhen() async throws {
        let fixture = try fixture()
        XCTAssertEqual(status(.anthropic, fixture),
                       ConnectionStatus(kind: .notSetUp, summary: "Not Set Up", problem: nil, models: nil))

        _ = try await fixture.connections.keep(listing(claudeKey, .anthropic, [haiku, sonnet]))
        _ = try await fixture.connections.keep(listing(projectKey, .openAI, [luna, RemoteModel(id: "gpt-image-2")]))

        XCTAssertEqual(status(.anthropic, fixture, at: start.addingTimeInterval(5 * 60)),
                       ConnectionStatus(kind: .connected, summary: "Connected, 2 models, checked 5 minutes ago",
                                        problem: nil, models: "2 models, checked 5 minutes ago"))
        XCTAssertEqual(status(.anthropic, fixture).summary, "Connected, 2 models, checked now")
        XCTAssertEqual(status(.anthropic, fixture, at: start.addingTimeInterval(-60)).summary,
                       "Connected, 2 models, checked now", "A clock set back says now")
        XCTAssertEqual(status(.openAI, fixture, at: start.addingTimeInterval(60 * 60)).summary,
                       "Connected, 1 model, checked 1 hour ago", "The models a person can choose")
        _ = try await fixture.connections.keep(APIKey(newClaudeKey), for: .anthropic)
        XCTAssertEqual(status(.anthropic, fixture),
                       ConnectionStatus(kind: .notChecked, summary: "Not Checked", problem: nil, models: nil))
    }

    func testWhatWentWrongIsSaidShortlyInTheRowAndInFullInTheSheetBesideWhatIsStillListed() async throws {
        let fixture = try fixture()
        _ = try await fixture.connections.keep(listing(claudeKey, .anthropic, [haiku]))
        let listed = "1 model, checked now"
        let failures: [(GenerationError, String, String)] = [
            (rejected, "Key Rejected", "Anthropic didn't accept this key."),
            (GenerationError(kind: .accessDenied, message: "Your API key doesn't have access to Anthropic's models."),
             "Can't List Models", "This key can't list models. Check its permissions."),
            (GenerationError(kind: .network, message: "Can't reach api.anthropic.com."),
             "Can't Reach Anthropic", "Can't reach api.anthropic.com. Check your connection."),
            (GenerationError(kind: .regionUnavailable, message: "Anthropic isn't available in your region."),
             "Not Available in Your Region", "Anthropic isn't available in your region."),
            (GenerationError(kind: .overloaded, message: "Anthropic couldn't answer just now. Try again."),
             "Can't List Models", "Anthropic couldn't answer just now. Try again."),
        ]

        for (error, summary, problem) in failures {
            fixture.providers.answer(.anthropic, with: .failure(error))
            await fixture.connections.refresh(.anthropic)
            XCTAssertEqual(status(.anthropic, fixture),
                           ConnectionStatus(kind: .listingProblem, summary: summary, problem: problem, models: listed),
                           "\(error.kind)")
        }
        fixture.keychain.answer(errSecItemNotFound, to: .copy)
        await fixture.connections.refresh(.anthropic)
        XCTAssertEqual(status(.anthropic, fixture),
                       ConnectionStatus(kind: .keyProblem, summary: "Key Missing",
                                        problem: "Keeptide can't find the Anthropic API key in your keychain.",
                                        models: listed))
        fixture.keychain.answer(errSecAuthFailed, to: .copy)
        await fixture.connections.refresh(.anthropic)
        XCTAssertEqual(status(.anthropic, fixture),
                       ConnectionStatus(kind: .keyProblem, summary: "Can't Read Key",
                                        problem: "Keeptide couldn't read the Anthropic API key from your keychain.",
                                        models: listed))
        fixture.keychain.answer(errSecSuccess, data: Data(projectKey.utf8), to: .copy)
        await fixture.connections.refresh(.anthropic)
        XCTAssertEqual(status(.anthropic, fixture),
                       ConnectionStatus(kind: .keyProblem, summary: "Can't Use Key",
                                        problem: CredentialError.notProvidersKey(.anthropic).message, models: listed))
    }

    func testAKeyBeingCheckedOrChangedIsSaidSoAChangeBeforeACheck() async throws {
        let fixture = try fixture()
        _ = try await fixture.connections.keep(listing(claudeKey, .anthropic, [haiku]))
        let connections = fixture.connections
        let keychain = fixture.keychain
        let key = APIKey(newClaudeKey)
        let start = self.start
        let seen = Seen()
        fixture.providers.whileListing {
            seen.keep(await ConnectionStatus(of: .anthropic, in: connections, now: start))
            let adding = Signal()
            let release = DispatchSemaphore(value: 0)
            keychain.whileAdding {
                adding.give()
                release.wait()
            }
            let change = Task { @MainActor in try? await connections.keep(key, for: .anthropic) }
            _ = await adding.wait()
            seen.keep(await ConnectionStatus(of: .anthropic, in: connections, now: start))
            release.signal()
            _ = await change.value
        }

        await fixture.connections.refresh(.anthropic)

        XCTAssertEqual(seen.statuses.map(\.summary), ["Checking…", "Updating…"])
        XCTAssertEqual(seen.statuses.map(\.kind), [.busy, .busy])
        XCTAssertEqual(seen.statuses.map(\.models), ["1 model, checked now", "1 model, checked now"])
    }

    // MARK: Adding a key

    func testAPastedKeyIsCheckedAndItsProviderToldFromItsBeginning() async throws {
        let fixture = try fixture()
        let setup = setup(fixture)

        setup.pasted = "  \(claudeKey)\n"

        XCTAssertEqual(setup.provider, .anthropic)
        XCTAssertTrue(setup.providerIsGuessed)
        XCTAssertNil(setup.keyProblem)
        setup.pasted = "sk-ant-api03 synthetic"
        XCTAssertEqual(setup.keyProblem, "The key contains spaces.")
        setup.pasted = "sk-ant-admin01-synthetic"
        XCTAssertEqual(setup.keyProblem, "Admin API keys can't be used with models. Paste an API key instead.")
        setup.pasted = " \n"
        XCTAssertNil(setup.keyProblem, "Nothing pasted is nothing to say")
        XCTAssertNil(setup.provider, "Nor is a provider told from it")
        XCTAssertFalse(setup.providerIsGuessed)
        XCTAssertEqual(setup.connection, .idle)
        setup.pasted = legacyKey
        XCTAssertEqual(setup.provider, .openAI)
        XCTAssertTrue(setup.providerIsGuessed)
        setup.choose(.anthropic)
        XCTAssertFalse(setup.providerIsGuessed)
        XCTAssertEqual(setup.keyProblem, CredentialError.notProvidersKey(.anthropic).message)
        XCTAssertFalse(setup.canConnect)
        await setup.connectionSettled()
        XCTAssertTrue(fixture.providers.asked.isEmpty)
    }

    func testAKeyIsSentOnlyOnceItsProviderIsCertainOrChosen() async throws {
        let fixture = try fixture()
        fixture.providers.answer(.openAI, with: .success([luna]))
        let setup = setup(fixture)

        setup.pasted = legacyKey
        await setup.connectionSettled()

        XCTAssertTrue(fixture.providers.asked.isEmpty, "A key that only begins with sk- isn't sent by itself")
        XCTAssertEqual(setup.connection, .idle)
        XCTAssertTrue(setup.canConnect)
        setup.connect()
        await setup.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.map(\.key), [legacyKey])
        XCTAssertEqual(setup.connection, .connected(models: 1))
        XCTAssertEqual(fixture.pauses.durations, [], "Connect doesn't wait for typing to rest")
        let chosen = self.setup(fixture)
        chosen.pasted = legacyKey
        chosen.choose(.openAI)
        await chosen.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.count, 2, "Or once a person chose its provider")
        chosen.choose(.openAI)
        chosen.pasted = " \(legacyKey)\n"
        await chosen.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.count, 2, "Choosing or pasting the same again sends nothing more")
        chosen.pasted = ""
        XCTAssertFalse(chosen.canConnect)
        chosen.connect()
        await chosen.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.count, 2, "Nor once the key is cleared")
        let project = self.setup(fixture)
        project.pasted = projectKey
        await project.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.last?.key, projectKey, "Or once its beginning is OpenAI's own")
        XCTAssertFalse(project.canConnect)
        project.connect()
        await project.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.count, 3, "Nor does Connect then")
        project.pasted = legacyKey
        XCTAssertEqual(project.connection, .idle, "A key that isn't sent by itself waits for Connect")
        XCTAssertTrue(project.canConnect)
        let service = self.setup(fixture)
        service.pasted = serviceKey
        await service.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.last?.key, serviceKey, "As is a service account's")
        XCTAssertEqual(fixture.pauses.durations, Array(repeating: .milliseconds(500), count: 3),
                       "Each after typing rests")
    }

    func testOnlyTheLastKeyTypedIsSent() async throws {
        let fixture = try fixture()
        let setup = setup(fixture)

        setup.pasted = claudeKey
        setup.pasted = newClaudeKey
        await setup.connectionSettled()

        XCTAssertEqual(fixture.providers.asked.map(\.key), [newClaudeKey])
        let closed = self.setup(fixture)
        closed.pasted = claudeKey
        closed.cancel()
        await closed.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.count, 1, "Nor one whose sheet closed meanwhile")
        XCTAssertEqual(closed.connection, .idle)
    }

    func testWhatTheProviderSaysOfTheKeyIsSaidAndItsRecommendedModelsChosen() async throws {
        let fixture = try fixture()
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        fixture.choices.setEngine(.cloud(.anthropic), for: .extractText)
        let setup = setup(fixture)

        setup.pasted = claudeKey

        XCTAssertEqual(setup.connection, .connecting)
        await setup.connectionSettled()
        XCTAssertEqual(setup.connection, .connected(models: 2))
        XCTAssertEqual(setup.translationModel, "claude-haiku-5-5")
        XCTAssertEqual(setup.textRecognitionModel, "claude-haiku-5-5")
        XCTAssertEqual(setup.menu(for: .translate)?.recommended?.id, "claude-haiku-5-5")
        XCTAssertEqual(setup.menu(for: .extractText)?.item(for: "claude-sonnet-5-5")?.isEnabled, false)
        XCTAssertFalse(setup.useForTranslation, "Keeping a first key changes where no request goes")
        XCTAssertFalse(setup.useForTextRecognition, "Whatever an earlier key left")
        XCTAssertTrue(setup.canSave)
        fixture.providers.answer(.anthropic, with: .failure(rejected))
        setup.pasted = newClaudeKey
        await setup.connectionSettled()
        XCTAssertEqual(setup.connection, .failed("Anthropic didn't accept this key."))
        XCTAssertNil(setup.menu(for: .translate))
        XCTAssertFalse(setup.canSave)
        XCTAssertTrue(setup.canConnect, "To try again")
        fixture.providers.answer(.anthropic, with: .failure(GenerationError(kind: .network, message: "No.")))
        setup.connect()
        await setup.connectionSettled()
        XCTAssertEqual(setup.connection, .failed("Can't reach api.anthropic.com. Check your connection."))
        fixture.providers.answer(.anthropic, with: .failure(CancellationError()))
        setup.connect()
        await setup.connectionSettled()
        XCTAssertEqual(setup.connection, .failed("The response ended unexpectedly."),
                       "A request cancelled by no one fails rather than goes on")
    }

    func testAConnectionWithAnEarlierKeyOrProviderIsLetGo() async throws {
        for earlier in [Result<[RemoteModel], any Error>.success([sonnet]), .failure(rejected)] {
            let fixture = try fixture()
            let setup = setup(fixture)
            let providers = fixture.providers
            let newKey = newClaudeKey
            let haiku = self.haiku
            providers.answer(.anthropic, with: earlier)
            providers.whileListing {
                // The earlier key's list comes back only once the new key's has.
                providers.answer(.anthropic, with: .success([haiku]))
                await MainActor.run { setup.pasted = newKey }
                await setup.connectionSettled()
            }

            setup.pasted = claudeKey
            await setup.connectionSettled()

            XCTAssertEqual(providers.asked.map(\.key), [claudeKey, newClaudeKey])
            XCTAssertEqual(setup.connection, .connected(models: 1), "\(earlier)")
            XCTAssertEqual(setup.translationModel, "claude-haiku-5-5")
            let kept = await setup.save()
            XCTAssertTrue(kept)
            XCTAssertEqual(fixture.connections.credentials[.anthropic]?.lastFour, "EfGh")
        }
        let fixture = try fixture()
        let setup = setup(fixture)
        fixture.providers.whileListing { await MainActor.run { setup.choose(.openAI) } }
        setup.pasted = claudeKey
        await setup.connectionSettled()
        XCTAssertEqual(setup.connection, .idle, "Nor is one for a provider no longer chosen")
        XCTAssertEqual(setup.keyProblem, CredentialError.otherProvidersKey(.anthropic).message)
    }

    // MARK: Keeping it

    func testDoneKeepsTheKeyThenWhatWasChosenForgettingWhatAnEarlierKeyLeft() async throws {
        let fixture = try fixture()
        fixture.choices.setEngine(.cloud(.anthropic), for: .translate)
        fixture.choices.setModel("claude-opus-5-5", for: .translate, from: .anthropic)
        fixture.choices.remember(.text, to: .anthropic)
        fixture.choices.setEngine(.cloud(.openAI), for: .extractText)
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet, opus]))
        let setup = setup(fixture)
        XCTAssertFalse(setup.canSave)
        let notYet = await setup.save()
        XCTAssertFalse(notYet)
        setup.pasted = claudeKey
        await setup.connectionSettled()
        XCTAssertEqual(setup.translationModel, "claude-haiku-5-5", "Not a model an earlier key left")
        XCTAssertFalse(setup.useForTranslation, "Nor where it left requests going")
        setup.translationModel = "claude-sonnet-5-5"

        let kept = await setup.save()

        XCTAssertTrue(kept)
        XCTAssertEqual(fixture.connections.credentials[.anthropic]?.lastFour, "AbCd")
        XCTAssertEqual(fixture.connections.listed[.anthropic]?.models, [haiku, sonnet, opus])
        XCTAssertEqual(fixture.choices.engine(for: .translate), .onThisMac, "What an earlier key left is forgotten")
        XCTAssertEqual(fixture.choices.engine(for: .extractText), .cloud(.openAI), "Another provider's stays")
        XCTAssertEqual(fixture.choices.model(for: .translate, from: .anthropic), "claude-sonnet-5-5")
        XCTAssertEqual(fixture.choices.model(for: .extractText, from: .anthropic), "claude-haiku-5-5")
        XCTAssertTrue(fixture.choices.needsAsking(before: .text, to: .anthropic))
        XCTAssertNil(setup.saveProblem)
    }

    func testDoneKeepsWhatWasChosenWhenItWasPressed() async throws {
        let fixture = try fixture()
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        let setup = await connected(fixture, claudeKey)
        setup.useForTranslation = true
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
        XCTAssertTrue(setup.isSaving)
        XCTAssertFalse(setup.canSave)
        setup.translationModel = "claude-sonnet-5-5"
        setup.useForTranslation = false
        setup.pasted = newClaudeKey
        XCTAssertEqual(setup.pasted, claudeKey, "Nor another key")
        setup.choose(.openAI)
        XCTAssertFalse(setup.canConnect)
        release.signal()
        let kept = await saving.value

        XCTAssertTrue(kept)
        XCTAssertEqual(fixture.choices.model(for: .translate, from: .anthropic), "claude-haiku-5-5")
        XCTAssertEqual(fixture.choices.engine(for: .translate), .cloud(.anthropic))
        XCTAssertEqual(setup.provider, .anthropic, "Nothing else is taken while the key is kept")
        XCTAssertEqual(fixture.providers.asked.count, 1)
    }

    func testATaskToUseAProviderByDefaultNeedsAModel() async throws {
        let fixture = try fixture()
        fixture.providers.answer(.anthropic, with: .success([sonnet, opus]))
        let setup = await connected(fixture, claudeKey)
        XCTAssertNil(setup.textRecognitionModel, "None is recommended")
        XCTAssertTrue(setup.canSave)

        setup.useForTextRecognition = true

        XCTAssertFalse(setup.canSave)
        let notKept = await setup.save()
        XCTAssertFalse(notKept)
        XCTAssertNil(fixture.connections.credentials[.anthropic])
        setup.textRecognitionModel = "claude-opus-5-5"
        XCTAssertTrue(setup.canSave)
        setup.useForTranslation = true
        XCTAssertFalse(setup.canSave, "Nor for translation")
        setup.translationModel = "claude-sonnet-5-5"
        XCTAssertTrue(setup.canSave)
    }

    func testAKeyTheKeychainWontKeepChangesNothingChosen() async throws {
        let fixture = try fixture()
        fixture.choices.setEngine(.cloud(.anthropic), for: .translate)
        fixture.choices.remember(.text, to: .anthropic)
        fixture.providers.answer(.anthropic, with: .success([haiku]))
        let setup = await connected(fixture, claudeKey)
        setup.useForTextRecognition = true
        fixture.keychain.answer(errSecAuthFailed, to: .add)

        let kept = await setup.save()

        XCTAssertFalse(kept)
        XCTAssertEqual(setup.saveProblem, "Keeptide couldn't save the Anthropic API key in your keychain.")
        XCTAssertEqual(fixture.choices.engine(for: .translate), .cloud(.anthropic))
        XCTAssertEqual(fixture.choices.engine(for: .extractText), .onThisMac)
        XCTAssertNil(fixture.choices.model(for: .translate, from: .anthropic))
        XCTAssertFalse(fixture.choices.needsAsking(before: .text, to: .anthropic))
        XCTAssertTrue(setup.canSave, "To try again")
        setup.pasted = newClaudeKey
        XCTAssertNil(setup.saveProblem, "Another key clears what went wrong")
        await setup.connectionSettled()
    }

    func testAddingAKeyForAProviderThatHasOneStartsFromWhatIsChosenAndSaysWhatItReplaces() async throws {
        let saved = NSTimeZone.default
        addTeardownBlock { NSTimeZone.default = saved }
        NSTimeZone.default = TimeZone(identifier: "UTC")!
        let fixture = try fixture()
        _ = try await fixture.connections.keep(listing(claudeKey, .anthropic, [haiku, opus]))
        fixture.choices.setEngine(.cloud(.anthropic), for: .translate)
        fixture.choices.setModel("claude-opus-5-5", for: .translate, from: .anthropic)
        fixture.choices.setModel("claude-sonnet-5-5", for: .extractText, from: .anthropic)
        fixture.choices.remember(.text, to: .anthropic)
        fixture.providers.answer(.anthropic, with: .success([haiku, opus, sonnet]))

        let setup = await connected(fixture, newClaudeKey)

        XCTAssertEqual(setup.replacement, "This replaces the Anthropic API key you added on Nov 11, 2026.")
        XCTAssertTrue(setup.useForTranslation, "As Anthropic is used now")
        XCTAssertFalse(setup.useForTextRecognition)
        XCTAssertEqual(setup.translationModel, "claude-opus-5-5", "The model chosen, listed again")
        XCTAssertEqual(setup.textRecognitionModel, "claude-haiku-5-5",
                       "The recommended one, in place of one that can't read images")
        setup.useForTranslation = false
        let kept = await setup.save()
        XCTAssertTrue(kept)
        XCTAssertEqual(fixture.connections.credentials[.anthropic]?.lastFour, "EfGh")
        XCTAssertEqual(fixture.choices.engine(for: .translate), .onThisMac, "No longer used, as unchecked")
        XCTAssertFalse(fixture.choices.needsAsking(before: .text, to: .anthropic), "What was answered stays")
        XCTAssertNil(self.setup(fixture).replacement, "Until a provider is told from a key")
        let openAI = self.setup(fixture)
        openAI.pasted = projectKey
        XCTAssertNil(openAI.replacement, "A provider without a key has nothing to replace")
        await openAI.connectionSettled()
    }

    func testReplacingAProvidersKeyKeepsToThatProvider() async throws {
        let fixture = try fixture()
        _ = try await fixture.connections.keep(listing(projectKey, .openAI, [luna]))
        fixture.choices.setEngine(.cloud(.openAI), for: .translate)
        fixture.choices.setEngine(.cloud(.openAI), for: .extractText)

        let setup = setup(fixture, replacing: .openAI)

        XCTAssertEqual(setup.provider, .openAI)
        XCTAssertFalse(setup.providerIsGuessed)
        setup.pasted = claudeKey
        XCTAssertEqual(setup.keyProblem, "This key is for Anthropic, not OpenAI.")
        setup.choose(.anthropic)
        XCTAssertEqual(setup.provider, .openAI, "Its provider can't be changed")
        await setup.connectionSettled()
        XCTAssertTrue(fixture.providers.asked.isEmpty)
        setup.pasted = legacyKey
        await setup.connectionSettled()
        XCTAssertEqual(fixture.providers.asked.map(\.key), [legacyKey], "Its provider is certain")
        XCTAssertTrue(setup.useForTranslation)
        XCTAssertTrue(setup.useForTextRecognition)
    }

    func testAReplacementTheKeychainWontMakeSaysWhetherTheEarlierKeyIsThere() async throws {
        let fixture = try fixture()
        _ = try await fixture.connections.keep(listing(claudeKey, .anthropic, [haiku]))
        fixture.providers.answer(.anthropic, with: .success([haiku]))
        let setup = await connected(fixture, newClaudeKey, replacing: .anthropic)
        fixture.keychain.answer(errSecAuthFailed, to: .delete)

        let notRemoved = await setup.save()

        XCTAssertFalse(notRemoved)
        XCTAssertEqual(setup.saveProblem, """
            Keeptide couldn't replace the Anthropic API key in your keychain. The earlier key is still there.
            """)
        fixture.keychain.answer(errSecAuthFailed, to: .add)
        let notSaved = await setup.save()
        XCTAssertFalse(notSaved)
        XCTAssertEqual(setup.saveProblem, """
            Keeptide couldn't save the new Anthropic API key in your keychain, and the earlier one was removed. \
            Try again.
            """)
        let retried = await setup.save()
        XCTAssertTrue(retried, "As it says")
        XCTAssertEqual(fixture.connections.credentials[.anthropic]?.lastFour, "EfGh")
        XCTAssertNil(setup.saveProblem)
    }
}

/// How long each pause before connecting was asked to be, without waiting.
private final class Pauses: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [Duration] = []

    var durations: [Duration] { lock.withLock { asked } }

    func record(_ duration: Duration) {
        lock.withLock { asked.append(duration) }
    }
}

/// What was seen, from any thread.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [ConnectionStatus] = []

    var statuses: [ConnectionStatus] { lock.withLock { seen } }

    func keep(_ status: ConnectionStatus) {
        lock.withLock { seen.append(status) }
    }
}
