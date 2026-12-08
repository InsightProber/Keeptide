import Observation
import Security
import XCTest
@testable import Keeptide

/// Settings' Edit sheet for a provider's key: what it shows of the key and how the connection stands, checking the
/// key again, the models and default use, which change at once, and replacing or removing the key. The keychain, the
/// providers and the clock are stand-ins, preferences a suite of each test's own, and the keys synthetic.
@MainActor
final class CloudKeyEditorTests: XCTestCase {
    private let claudeKey = "sk-ant-api03-synthetic-key-for-tests-only-AbCd"
    private let newClaudeKey = "sk-ant-api03-another-synthetic-key-for-tests-EfGh"
    private let shortKey = "sk-ant-api03-short-synthetic-0001"
    /// 2026-11-11, at noon in UTC.
    private let start = Date(timeIntervalSince1970: 1_794_355_200 + 12 * 60 * 60)
    private let haiku = RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true)
    private let sonnet = RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", readsImages: false)

    private struct Fixture {
        let keychain: KeychainStandIn
        let providers: ProvidersStandIn
        let clock: TestClock
        let connections: ProviderConnections
        let choices: CloudModelPreferences
    }

    /// Stand-ins, with `credential` already in the preferences as Keeptide keeps what it knows of a key, if given.
    private func fixture(storing credential: Credential? = nil) throws -> Fixture {
        let suiteName = "CloudKeyEditorTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        if let credential {
            defaults.set(try JSONEncoder().encode(credential),
                         forKey: "cloudModels.\(credential.provider.rawValue).credential")
        }
        let keychain = KeychainStandIn()
        let providers = ProvidersStandIn()
        let clock = TestClock(start)
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: keychain, now: { clock.now }),
                                              list: providers.list, now: { clock.now })
        return Fixture(keychain: keychain, providers: providers, clock: clock, connections: connections,
                       choices: CloudModelPreferences(defaults: defaults, timeZone: TimeZone(identifier: "UTC")!))
    }

    private func editor(_ fixture: Fixture, for provider: ProviderPreset.ID = .anthropic) -> KeyEditorModel {
        let clock = fixture.clock
        return KeyEditorModel(provider: provider, connections: fixture.connections, preferences: fixture.choices,
                              now: { clock.now })
    }

    /// Keeps `key`, or the Claude key, as Anthropic's, with `models` listed for it now, or none.
    private func keep(_ fixture: Fixture, _ key: String? = nil, listing models: [RemoteModel]? = nil) async throws {
        let key = APIKey(key ?? claudeKey)
        if let models {
            let listing = ProviderListing(key: key, provider: .anthropic, models: models, listed: fixture.clock.now)
            _ = try await fixture.connections.keep(listing)
        } else {
            _ = try await fixture.connections.keep(key, for: .anthropic)
        }
    }

    // MARK: The key and how it stands

    func testTheSheetShowsTheKeysEndWhenItWasAddedAndHowItStands() async throws {
        let saved = NSTimeZone.default
        addTeardownBlock { NSTimeZone.default = saved }
        NSTimeZone.default = TimeZone(identifier: "UTC")!
        let fixture = try fixture()
        let editor = editor(fixture)
        XCTAssertNil(editor.key)
        XCTAssertNil(editor.added)
        XCTAssertEqual(editor.status.kind, .notSetUp)

        try await keep(fixture, listing: [haiku, sonnet])

        XCTAssertEqual(editor.key, "••••AbCd")
        XCTAssertEqual(editor.added, "Added Nov 11, 2026")
        XCTAssertEqual(editor.status.kind, .connected)
        XCTAssertEqual(editor.status.summary, "Connected, 2 models, checked now")
        fixture.clock.now = start.addingTimeInterval(60 * 60)
        XCTAssertEqual(editor.status.summary, "Connected, 2 models, checked 1 hour ago", "As it stands now")
        try await keep(fixture, shortKey)
        XCTAssertEqual(editor.key, "••••", "The end of a short key isn't shown")
    }

    func testNoMoreThanAKeysLastFourCharactersAreShown() throws {
        let kept = Credential(id: UUID(), provider: .anthropic, lastFour: "long-AbCd", added: start)
        let fixture = try fixture(storing: kept)

        XCTAssertEqual(editor(fixture).key, "••••AbCd", "Whatever the preferences hold")
    }

    func testTheSheetFollowsTheKeyTheModelsListedAndTheChoices() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)
        let replaced = Flag()
        withObservationTracking {
            _ = editor.key
        } onChange: {
            replaced.set()
        }

        try await keep(fixture, newClaudeKey, listing: [haiku])

        XCTAssertTrue(replaced.isSet)
        let listed = Flag()
        withObservationTracking {
            _ = editor.menu(for: .translate)
        } onChange: {
            listed.set()
        }
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        await editor.checkAgain()
        XCTAssertTrue(listed.isSet)
        let chosen = Flag()
        withObservationTracking {
            _ = editor.menu(for: .translate)
        } onChange: {
            chosen.set()
        }
        editor.choose("claude-haiku-5-5", for: .translate)
        XCTAssertTrue(chosen.isSet)
        let modelChosen = Flag()
        withObservationTracking {
            _ = editor.canBeDefault(for: .extractText)
        } onChange: {
            modelChosen.set()
        }
        editor.choose("claude-haiku-5-5", for: .extractText)
        XCTAssertTrue(modelChosen.isSet)
        let checked = Flag()
        withObservationTracking {
            _ = editor.status
        } onChange: {
            checked.set()
        }
        await editor.checkAgain()
        XCTAssertTrue(checked.isSet)
        let removed = Flag()
        withObservationTracking {
            _ = editor.canBeDefault(for: .translate)
        } onChange: {
            removed.set()
        }
        _ = await editor.remove()
        XCTAssertTrue(removed.isSet)
    }

    func testWhatWentWrongCheckingTheKeyIsSaidInFull() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)
        fixture.keychain.answer(errSecItemNotFound, to: .copy)

        await editor.checkAgain()

        XCTAssertEqual(editor.status.summary, "Key Missing")
        XCTAssertEqual(editor.status.problem, "Keeptide can't find the Anthropic API key in your keychain.")
        XCTAssertEqual(editor.key, "••••AbCd", "Its end is still known")
        XCTAssertTrue(editor.canChange, "To replace or remove it")
    }

    func testCheckAgainListsTheModelsAgain() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        let editor = editor(fixture)
        XCTAssertTrue(editor.canCheckAgain)

        await editor.checkAgain()

        XCTAssertEqual(fixture.providers.asked.map(\.key), [claudeKey])
        XCTAssertEqual(fixture.connections.listed[.anthropic]?.models, [haiku, sonnet])
        XCTAssertEqual(editor.status.summary, "Connected, 2 models, checked now")
        XCTAssertFalse(self.editor(fixture, for: .openAI).canCheckAgain, "A provider without a key has none to check")
    }

    func testCheckAgainWaitsWhileTheKeyIsCheckedOrChanged() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)
        let seen = Seen()
        fixture.providers.whileListing {
            seen.keep(await editor.canCheckAgain)
            await editor.checkAgain()
        }

        await editor.checkAgain()

        XCTAssertEqual(seen.values, [false], "Nor while it's being checked")
        XCTAssertEqual(fixture.providers.asked.count, 1)
        let adding = Signal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.keychain.whileAdding {
            adding.give()
            release.wait()
        }
        let connections = fixture.connections
        let key = APIKey(newClaudeKey)
        let change = Task { try await connections.keep(key, for: .anthropic) }
        let held = await adding.wait()
        XCTAssertTrue(held)
        XCTAssertFalse(editor.canCheckAgain, "Nor while it's being changed")
        await editor.checkAgain()
        XCTAssertEqual(fixture.providers.asked.count, 1)
        release.signal()
        _ = try await change.value
        XCTAssertTrue(editor.canCheckAgain)
    }

    // MARK: Models and default use

    func testTheMenusAreOfTheModelsLastListedWithTheModelChosen() async throws {
        let fixture = try fixture()
        try await keep(fixture)
        fixture.choices.setModel("claude-gone", for: .translate, from: .anthropic)
        let editor = editor(fixture)

        XCTAssertEqual(editor.menu(for: .translate).missingChoice,
                       ModelMenu.Item(id: "claude-gone", title: "claude-gone", isEnabled: true, help: nil),
                       "Before the models are listed, the model chosen is shown as it is")
        XCTAssertNil(editor.menu(for: .translate).recommended)
        editor.choose("claude-haiku-5-5", for: .translate)
        XCTAssertEqual(editor.model(for: .translate), "claude-gone", "Nothing else, before the models are listed")
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        await editor.checkAgain()
        let menu = editor.menu(for: .translate)
        XCTAssertEqual(menu.recommended?.id, "claude-haiku-5-5")
        XCTAssertEqual(menu.missingChoice?.title, "claude-gone (No longer available)")
        XCTAssertEqual(menu.missingChoice?.isEnabled, false)
        XCTAssertEqual(editor.menu(for: .extractText).item(for: "claude-sonnet-5-5")?.isEnabled, false)
        editor.choose("claude-sonnet-5-5", for: .translate)
        XCTAssertNil(editor.menu(for: .translate).missingChoice, "The menu follows the choice")
    }

    func testAModelChosenChangesAtOnceButOnlyToOneTheMenuOffers() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku, sonnet])
        let editor = editor(fixture)
        XCTAssertNil(editor.model(for: .translate))

        editor.choose("claude-sonnet-5-5", for: .translate)

        XCTAssertEqual(fixture.choices.model(for: .translate, from: .anthropic), "claude-sonnet-5-5")
        XCTAssertEqual(editor.model(for: .translate), "claude-sonnet-5-5")
        editor.choose("claude-sonnet-5-5", for: .extractText)
        XCTAssertNil(fixture.choices.model(for: .extractText, from: .anthropic),
                     "Not one that can't read images, for text in them")
        editor.choose("claude-opus-5-5", for: .translate)
        XCTAssertEqual(editor.model(for: .translate), "claude-sonnet-5-5", "Nor one the key's list doesn't have")
        editor.choose("claude-haiku-5-5", for: .extractText)
        XCTAssertEqual(editor.model(for: .extractText), "claude-haiku-5-5")
    }

    func testATaskUsesTheProviderByDefaultOnlyOnceAModelIsChosen() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.choices.setEngine(.cloud(.openAI), for: .extractText)
        let editor = editor(fixture)
        XCTAssertFalse(editor.canBeDefault(for: .translate))

        editor.setDefault(true, for: .translate)

        XCTAssertEqual(fixture.choices.engine(for: .translate), .onThisMac, "Not without a model")
        editor.choose("claude-haiku-5-5", for: .translate)
        XCTAssertTrue(editor.canBeDefault(for: .translate))
        editor.setDefault(true, for: .translate)
        XCTAssertEqual(fixture.choices.engine(for: .translate), .cloud(.anthropic))
        XCTAssertTrue(editor.isDefault(for: .translate))
        editor.setDefault(false, for: .translate)
        XCTAssertEqual(fixture.choices.engine(for: .translate), .onThisMac)
        XCTAssertFalse(editor.isDefault(for: .translate))
        XCTAssertFalse(editor.isDefault(for: .extractText), "Another provider's is its own")
        editor.choose("claude-haiku-5-5", for: .extractText)
        editor.setDefault(false, for: .extractText)
        XCTAssertEqual(fixture.choices.engine(for: .extractText), .cloud(.openAI))
    }

    func testATaskUsesTheProviderByDefaultOnlyWithAModelTheMenuOffers() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)
        editor.choose("claude-haiku-5-5", for: .translate)
        editor.setDefault(true, for: .translate)
        fixture.providers.answer(.anthropic, with: .success([sonnet]))

        await editor.checkAgain()

        XCTAssertFalse(editor.canBeDefault(for: .translate), "Not once the model chosen is no longer listed")
        XCTAssertTrue(editor.isDefault(for: .translate))
        editor.setDefault(false, for: .translate)
        XCTAssertEqual(fixture.choices.engine(for: .translate), .onThisMac, "It can always be turned off")
        editor.setDefault(true, for: .translate)
        XCTAssertEqual(fixture.choices.engine(for: .translate), .onThisMac)
        try await keep(fixture, newClaudeKey)
        XCTAssertTrue(editor.canBeDefault(for: .translate), "Before a key's models are listed, the model chosen is")
        fixture.choices.setModel("gpt-6-luna", for: .translate, from: .openAI)
        XCTAssertFalse(self.editor(fixture, for: .openAI).canBeDefault(for: .translate),
                       "Nor for a provider without a key")
    }

    // MARK: Replacing and removing the key

    func testReplacingTheKeyKeepsToItsProvider() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)
        XCTAssertTrue(editor.canChange)
        XCTAssertFalse(self.editor(fixture, for: .openAI).canChange, "A provider without a key has none to change")

        let replacement = editor.beginReplacing()

        XCTAssertEqual(replacement.replacing, .anthropic)
        XCTAssertEqual(replacement.provider, .anthropic)
        fixture.providers.answer(.anthropic, with: .success([haiku, sonnet]))
        replacement.pasted = newClaudeKey
        await replacement.connectionSettled()
        let saved = await replacement.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(editor.key, "••••EfGh", "The sheet follows the new key")
        XCTAssertEqual(editor.menu(for: .translate).series.flatMap(\.items).map(\.id),
                       ["claude-haiku-5-5", "claude-sonnet-5-5"])
    }

    func testRemovingTheKeyRemovesWhatWasChosenForTheProvider() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.choices.setModel("claude-haiku-5-5", for: .translate, from: .anthropic)
        fixture.choices.setEngine(.cloud(.anthropic), for: .translate)
        fixture.choices.setEngine(.cloud(.openAI), for: .extractText)
        fixture.choices.remember(.text, to: .anthropic)
        let editor = editor(fixture)
        XCTAssertEqual(editor.removalTitle, "Remove Anthropic API Key?")
        XCTAssertEqual(editor.removalMessage,
                       "Keeptide will remove the key from your keychain. Translation will use this Mac instead.")

        let removed = await editor.remove()

        XCTAssertTrue(removed)
        XCTAssertNil(fixture.connections.credentials[.anthropic])
        XCTAssertEqual(fixture.choices.engine(for: .translate), .onThisMac)
        XCTAssertEqual(fixture.choices.engine(for: .extractText), .cloud(.openAI), "Another provider's stays")
        XCTAssertNil(fixture.choices.model(for: .translate, from: .anthropic))
        XCTAssertTrue(fixture.choices.needsAsking(before: .text, to: .anthropic))
        XCTAssertNil(editor.key)
        XCTAssertEqual(editor.status.kind, .notSetUp)
        XCTAssertNil(editor.removeProblem)
    }

    func testWhatRemovingDoesIsSaidForTheTasksThatUseTheProvider() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)

        XCTAssertEqual(editor.removalMessage, "Keeptide will remove the key from your keychain.")
        fixture.choices.setEngine(.cloud(.anthropic), for: .extractText)
        XCTAssertEqual(editor.removalMessage,
                       "Keeptide will remove the key from your keychain. Text recognition will use this Mac instead.")
        fixture.choices.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertEqual(editor.removalMessage, """
            Keeptide will remove the key from your keychain. Text recognition and translation will use this Mac \
            instead.
            """)
    }

    func testAKeyTheKeychainWontRemoveStaysWithAllThatWasChosen() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        fixture.choices.setModel("claude-haiku-5-5", for: .translate, from: .anthropic)
        fixture.choices.setEngine(.cloud(.anthropic), for: .translate)
        let editor = editor(fixture)
        fixture.keychain.answer(errSecAuthFailed, to: .delete)

        let removed = await editor.remove()

        XCTAssertFalse(removed)
        XCTAssertEqual(editor.removeProblem,
                       "Keeptide couldn't remove the Anthropic API key from your keychain. Nothing has changed.")
        XCTAssertNotNil(fixture.connections.credentials[.anthropic])
        XCTAssertEqual(fixture.choices.engine(for: .translate), .cloud(.anthropic))
        XCTAssertEqual(fixture.choices.model(for: .translate, from: .anthropic), "claude-haiku-5-5")
        XCTAssertFalse(editor.isRemoving)
        XCTAssertTrue(editor.canChange, "To try again")
        try await keep(fixture, newClaudeKey, listing: [haiku])
        XCTAssertNil(editor.removeProblem, "Nor is it said once the key is another")
        fixture.keychain.answer(errSecAuthFailed, to: .delete)
        _ = await editor.remove()
        XCTAssertNotNil(editor.removeProblem)
        _ = editor.beginReplacing()
        XCTAssertNil(editor.removeProblem, "Nor once the key is being replaced")
        fixture.keychain.answer(errSecAuthFailed, to: .delete)
        _ = await editor.remove()
        XCTAssertNotNil(editor.removeProblem)
        await editor.checkAgain()
        XCTAssertNil(editor.removeProblem, "Nor once the key is checked again")
        let again = await editor.remove()
        XCTAssertTrue(again)
    }

    func testACheckThatIsntMadeLeavesWhatWentWrongSaid() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)
        fixture.keychain.answer(errSecAuthFailed, to: .delete)
        _ = await editor.remove()
        let adding = Signal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.keychain.whileAdding {
            adding.give()
            release.wait()
        }
        let connections = fixture.connections
        let key = APIKey(newClaudeKey)
        let change = Task { try await connections.keep(key, for: .anthropic) }
        let held = await adding.wait()
        XCTAssertTrue(held)

        await editor.checkAgain()

        XCTAssertNotNil(editor.removeProblem, "As the key is being changed, no check was made")
        XCTAssertEqual(fixture.providers.asked.count, 0)
        release.signal()
        _ = try await change.value
    }

    func testWhileTheKeyIsRemovedItCantBeChangedOrCheckedAgain() async throws {
        let fixture = try fixture()
        try await keep(fixture, listing: [haiku])
        let editor = editor(fixture)
        fixture.keychain.answer(errSecAuthFailed, to: .delete)
        _ = await editor.remove()
        XCTAssertNotNil(editor.removeProblem)
        let deleting = Signal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.keychain.whileDeleting {
            deleting.give()
            release.wait()
        }

        let removing = Task { await editor.remove() }
        let held = await deleting.wait()

        XCTAssertTrue(held)
        XCTAssertTrue(editor.isRemoving)
        XCTAssertNil(editor.removeProblem, "What went wrong before isn't said while it is tried again")
        XCTAssertFalse(editor.canChange)
        XCTAssertFalse(editor.canCheckAgain)
        let twice = await editor.remove()
        XCTAssertFalse(twice)
        XCTAssertNil(editor.removeProblem, "A press that can't be made says nothing")
        release.signal()
        let removed = await removing.value
        XCTAssertTrue(removed)
        XCTAssertFalse(editor.isRemoving)
        XCTAssertNil(fixture.connections.credentials[.anthropic])
    }
}

/// Whether something happened, from any thread.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var happened = false

    var isSet: Bool { lock.withLock { happened } }

    func set() {
        lock.withLock { happened = true }
    }
}

/// What was seen, from any thread.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Bool] = []

    var values: [Bool] { lock.withLock { seen } }

    func keep(_ value: Bool) {
        lock.withLock { seen.append(value) }
    }
}
