import Foundation
import Security
import Synchronization

/// Where a launch keeps API keys, and how it lists a provider's models and sends a person's requests.
enum CloudServices: Equatable, Sendable {
    /// The Mac's keychain, and the providers themselves.
    case system
    /// A keychain in memory and providers that are never reached, or, for a Debug build's UI tests, synthetic ones.
    case inMemory(syntheticProviders: Bool)
}

/// Whether this process runs tests: the app hosting the unit tests, or one under UI tests. In a Debug build, the Mac's
/// keychain and a client without a stand-in for the network refuse to work in it, so that no test can reach either,
/// whatever it was given.
enum TestRun {
    static let isActive: Bool = {
        let process = ProcessInfo.processInfo
        return process.environment["XCTestConfigurationFilePath"] != nil
            || process.environment["XCTestSessionIdentifier"] != nil || NSClassFromString("XCTestCase") != nil
            || process.arguments.contains("--ui-testing")
    }()

    /// Stops a Debug build that runs tests before it reaches `service`, which tests must never reach.
    static func refuse(_ service: @autoclosure () -> String) {
        #if DEBUG
        precondition(!isActive, "Tests must never reach \(service()).")
        #endif
    }
}

/// A keychain held in memory, for a launch that leaves the Mac's keychain alone, such as the app hosting the unit
/// tests, one under UI tests or one for checking direct paste by hand, and for an environment a test made. It finds
/// only items named as Keeptide's are, refuses any other, and keeps them only while it lasts: a UI test that relaunches
/// in the same session finds the key it added missing, as after one removed in Keychain Access.
final class MemoryKeychain: Keychain {
    private let items = Mutex<[String: Data]>([:])

    func add(_ item: [String: Any]) -> OSStatus {
        guard let account = Self.account(item), let data = item[kSecValueData as String] as? Data else {
            return errSecParam
        }
        return items.withLock { kept in
            guard kept[account] == nil else { return errSecDuplicateItem }
            kept[account] = data
            return errSecSuccess
        }
    }

    func copyData(matching query: [String: Any]) -> (status: OSStatus, data: Data?) {
        guard let account = Self.account(query) else { return (errSecParam, nil) }
        return items.withLock { kept in
            guard let data = kept[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func delete(matching query: [String: Any]) -> OSStatus {
        guard let account = Self.account(query) else { return errSecParam }
        return items.withLock { kept in
            kept.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    /// The identifier of the item `query` names, if it names one as Keeptide's are named.
    private static func account(_ query: [String: Any]) -> String? {
        guard query[kSecClass as String] as? String == kSecClassGenericPassword as String,
              query[kSecAttrService as String] as? String == KeychainCredentialStore.service else { return nil }
        return query[kSecAttrAccount as String] as? String
    }
}

extension ProviderConnections {
    /// Lists no provider's models, for a launch that must not reach the providers: each list fails as a host that
    /// can't be reached does.
    nonisolated static let unreachable: ModelLister = { provider, _ in
        throw cantReach(provider)
    }

    #if DEBUG
    /// Synthetic providers, for UI tests. A key with "-rejected-" in it isn't taken, even a synthetic one; one with
    /// "-slow-" in it is answered only after an hour, so that a test sees a check under way until it lets it go; one
    /// with "-synthetic-" in it lists a few of the provider's models; any other can't reach the provider. Nothing
    /// leaves the Mac.
    nonisolated static let synthetic: ModelLister = { provider, key in
        if key.value.contains("-rejected-") {
            throw GenerationError(kind: .keyRejected, message: "\(provider.displayName) didn't accept your API key.")
        }
        if key.value.contains("-slow-") { try await Task.sleep(for: .seconds(60 * 60)) }
        guard key.value.contains("-synthetic-") else { return try await unreachable(provider, key) }
        switch provider {
        case .anthropic:
            return [RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true),
                    RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", readsImages: true)]
        case .openAI:
            return [RemoteModel(id: "gpt-6-luna"), RemoteModel(id: "gpt-image-2")]
        }
    }
    #endif

    /// How connections kept in memory list models: from synthetic providers, when `synthetic` and the build is a
    /// Debug one, or else from none.
    nonisolated static func inMemoryLister(synthetic: Bool) -> ModelLister {
        #if DEBUG
        if synthetic { return Self.synthetic }
        #endif
        return Self.unreachable
    }
}
