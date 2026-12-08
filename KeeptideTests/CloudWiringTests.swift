import Security
import Synchronization
import XCTest
@testable import Keeptide

/// How a launch connects the cloud models: where it keeps API keys and how it lists a provider's models. A launch for
/// tests, or for checking direct paste by hand, keeps keys in memory and reaches no provider, and only a Debug build's
/// UI test asks for synthetic providers. Each launch's choice is checked as it is decided, and the stand-ins on their
/// own: no test here holds the Mac's keychain or a client that reaches a provider. The keys are synthetic.
@MainActor
final class CloudWiringTests: XCTestCase {
    private let underXCTest = ["XCTestConfigurationFilePath": "/synthetic/test.xctestconfiguration"]
    private let syntheticKey = APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd")

    private func launch(_ arguments: [String], _ environment: [String: String] = [:]) -> LaunchConfiguration {
        LaunchConfiguration(arguments: arguments, environment: environment)
    }

    func testOnlyALaunchForAPersonUsesTheMacsKeychainAndTheProviders() {
        let inMemory = CloudServices.inMemory(syntheticProviders: false)

        XCTAssertEqual(launch([]).cloudServices, .system)
        XCTAssertEqual(launch(["--synthetic-cloud-models"]).cloudServices, .system, "Asked for outside a UI test")
        XCTAssertEqual(launch([], underXCTest).cloudServices, inMemory, "The app that hosts the unit tests")
        XCTAssertEqual(launch(["--synthetic-cloud-models"], underXCTest).cloudServices, inMemory)
        XCTAssertEqual(launch(["--ui-testing"]).cloudServices, inMemory)
        XCTAssertEqual(launch(["--ui-testing", "--capture-test-session", UUID().uuidString]).cloudServices, inMemory)
        #if DEBUG
        XCTAssertEqual(launch(["--manual-paste-qa"]).cloudServices, inMemory)
        XCTAssertEqual(launch(["--ui-testing", "--synthetic-cloud-models"]).cloudServices,
                       .inMemory(syntheticProviders: true))
        #endif
    }

    func testALaunchForTestsOrAManualCheckIsSaidSo() {
        XCTAssertFalse(launch([]).isForTestsOrManualQA)
        XCTAssertTrue(launch([], underXCTest).isForTestsOrManualQA)
        XCTAssertTrue(launch(["--ui-testing"]).isForTestsOrManualQA)
        XCTAssertTrue(launch(["--ui-testing", "--capture-test-session", UUID().uuidString]).isForTestsOrManualQA)
        #if DEBUG
        XCTAssertTrue(launch(["--manual-paste-qa"]).isForTestsOrManualQA)
        #endif
    }

    func testAnEnvironmentMadeForTestsKeepsKeysInMemoryAndReachesNoProvider() {
        let connections = AppEnvironment().cloudConnections

        XCTAssertEqual(connections.services, .inMemory(syntheticProviders: false))
        XCTAssertTrue(connections.keepsKeysInMemory)
    }

    func testTheSessionAsksWithTheEnvironmentsChoicesAndKeys() {
        let environment = AppEnvironment()

        let consent = environment.captureSession.sendConsent
        XCTAssertTrue(consent?.preferences === environment.cloudChoices)
        XCTAssertTrue(consent?.connections === environment.cloudConnections)
    }

    func testTheProcessThatRunsTheTestsIsSaidToRunThem() {
        XCTAssertTrue(TestRun.isActive)
    }

    func testConnectionsInMemoryKeepKeysInMemoryAndListModelsFromStandIns() async throws {
        let suiteName = "CloudWiringTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))

        for synthetic in [false, true] {
            let connections = ProviderConnections(defaults: defaults,
                                                  services: .inMemory(syntheticProviders: synthetic))
            XCTAssertTrue(connections.keepsKeysInMemory)
            XCTAssertEqual(connections.services, .inMemory(syntheticProviders: synthetic))
        }
        let elsewhere = ProviderConnections(defaults: defaults,
                                            keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                            list: ProviderConnections.unreachable)
        XCTAssertFalse(elsewhere.keepsKeysInMemory, "A keychain other than the app's memory one")
        XCTAssertNil(elsewhere.services, "Made from parts, not for a launch")
        await assertFails(try await listed(by: ProviderConnections.inMemoryLister(synthetic: false), .anthropic,
                                           syntheticKey),
                          as: .network, saying: "Can't reach api.anthropic.com.")
        #if DEBUG
        let listed = try await listed(by: ProviderConnections.inMemoryLister(synthetic: true), .anthropic, syntheticKey)
        XCTAssertEqual(listed.map(\.id), ["claude-haiku-5-5", "claude-sonnet-5-5"])
        #endif
    }

    func testProvidersThatArentReachedFailAsAHostNotReachedDoes() async {
        await assertFails(try await ProviderConnections.unreachable(.anthropic, syntheticKey), as: .network,
                          saying: "Can't reach api.anthropic.com.")
        await assertFails(try await ProviderConnections.unreachable(.openAI, syntheticKey), as: .network,
                          saying: "Can't reach api.openai.com.")
    }

    #if DEBUG
    func testSyntheticProvidersListModelsForASyntheticKeyAndRejectARejectedOne() async throws {
        let list = { (provider: ProviderPreset.ID, key: APIKey) in
            try await self.listed(by: ProviderConnections.synthetic, provider, key)
        }

        let claude = try await list(.anthropic, syntheticKey)
        let openAI = try await list(.openAI, APIKey("sk-proj-synthetic-key-for-tests-only-0123-WxYz"))

        XCTAssertEqual(claude.map(\.id), ["claude-haiku-5-5", "claude-sonnet-5-5"])
        XCTAssertEqual(openAI.map(\.id), ["gpt-6-luna", "gpt-image-2"])
        await assertFails(try await list(.anthropic, APIKey("sk-ant-api03-rejected-synthetic-key-for-tests-AbCd")),
                          as: .keyRejected, saying: "Anthropic didn't accept your API key.")
        await assertFails(try await list(.anthropic, APIKey("sk-ant-api03-another-key-for-tests-only-AbCd")),
                          as: .network, saying: "Can't reach api.anthropic.com.")
    }

    func testASlowSyntheticKeyIsCheckedUntilTheCheckIsLetGo() async throws {
        let answered = Flag()
        let slowKey = APIKey("sk-ant-api03-slow-synthetic-key-for-tests-only-AbCd")
        let checking = Task {
            defer { answered.set() }
            return try await ProviderConnections.synthetic(.anthropic, slowKey)
        }

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(answered.isSet, "Still being checked")
        checking.cancel()
        let result = await checking.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }
    #endif

    func testAKeychainInMemoryKeepsReplacesAndRemovesKeys() async throws {
        let store = KeychainCredentialStore(keychain: MemoryKeychain())
        let other = APIKey("sk-ant-api03-another-synthetic-key-for-tests-EfGh")

        let saved = try await store.save(syntheticKey, for: .anthropic)
        let read = try await store.key(for: saved)
        let replaced = try await store.replace(saved, with: other)
        let reread = try await store.key(for: replaced)
        try await store.remove(replaced)

        XCTAssertEqual(read.value, syntheticKey.value)
        XCTAssertEqual(reread.value, other.value)
        do {
            _ = try await store.key(for: replaced)
            XCTFail("A removed key was read")
        } catch {
            XCTAssertEqual(error as? CredentialError, .missing(.anthropic))
        }
        try await store.remove(replaced)
    }

    func testAKeychainInMemoryFindsOnlyKeeptidesItemsAndRefusesAnyOther() {
        let keychain = MemoryKeychain()
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: KeychainCredentialStore.service,
                                   kSecAttrAccount as String: "synthetic", kSecValueData as String: Data("key".utf8)]
        var elsewhere = item
        elsewhere[kSecAttrService as String] = "synthetic.service"

        XCTAssertEqual(keychain.add(item), errSecSuccess)
        XCTAssertEqual(keychain.add(item), errSecDuplicateItem)
        XCTAssertEqual(keychain.add(elsewhere), errSecParam)
        XCTAssertEqual(keychain.copyData(matching: item).data, Data("key".utf8))
        XCTAssertEqual(keychain.copyData(matching: elsewhere).status, errSecParam)
        XCTAssertEqual(keychain.delete(matching: elsewhere), errSecParam)
        XCTAssertEqual(keychain.delete(matching: item), errSecSuccess)
        XCTAssertEqual(keychain.delete(matching: item), errSecItemNotFound)
        XCTAssertEqual(keychain.copyData(matching: item).status, errSecItemNotFound)
    }

    /// What `list` lists for `key`, or a failure once five seconds pass, so that a stand-in that answers far too
    /// slowly fails the test at once rather than holding it until the run's own limit.
    private func listed(by list: @escaping ModelLister, _ provider: ProviderPreset.ID,
                        _ key: APIKey) async throws -> [RemoteModel] {
        try await withThrowingTaskGroup(of: [RemoteModel].self) { group in
            group.addTask { try await list(provider, key) }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw TookTooLong()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TookTooLong() }
            return first
        }
    }

    private func assertFails(_ listing: @autoclosure () async throws -> [RemoteModel], as kind: GenerationError.Kind,
                             saying message: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await listing()
            XCTFail("Models were listed", file: file, line: line)
        } catch let error as GenerationError {
            XCTAssertEqual(error.kind, kind, file: file, line: line)
            XCTAssertEqual(error.message, message, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }
}

/// A stand-in that took far longer to answer than it should.
private struct TookTooLong: Error {}

/// Whether something happened, from any thread.
private final class Flag: Sendable {
    private let happened = Mutex(false)

    var isSet: Bool { happened.withLock { $0 } }

    func set() {
        happened.withLock { $0 = true }
    }
}
