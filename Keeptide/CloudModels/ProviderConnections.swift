import Foundation
import Observation

/// A provider's list of models as it was when last read whole, for one of its keys.
struct ListedModels: Equatable, Sendable {
    /// The identifier of the key it was listed for.
    let credential: UUID
    let models: [RemoteModel]
    /// When it was read.
    let checked: Date
}

/// The models a provider listed for a key not yet kept, as `ProviderConnections.connect` gives them: the key, the
/// provider and the list together, so that the list is kept with the key it was read for.
struct ProviderListing: Sendable {
    let key: APIKey
    let provider: ProviderPreset.ID
    let models: [RemoteModel]
    /// When the list was read.
    let listed: Date
}

/// Why the last check of a provider's key didn't list its models.
enum ConnectionFailure: Error, Equatable, Sendable {
    /// The key couldn't be read from the keychain, or is no longer there.
    case key(CredentialError)
    /// The provider didn't give its list.
    case listing(GenerationError)
}

/// Why a provider's key wasn't changed.
enum KeyChangeError: Error, Equatable, Sendable {
    /// Another change to the same provider's key is under way.
    case busy
}

/// Lists a provider's models with a key: the whole list, or why not.
typealias ModelLister = @Sendable (ProviderPreset.ID, APIKey) async throws -> [RemoteModel]

/// The connection Keeptide keeps to each provider: its API key, one at most, in the keychain; what is kept of the key
/// in this Mac's preferences; the models the provider listed for it when last asked; and how the last check went. A key
/// is sent only to the provider it is for, and read only to check it or to send a request a person asked for, never as
/// Keeptide opens. What is kept of each provider is read on its own, so that one that can't be read leaves the others
/// as they are, and what is kept of a provider this version doesn't know is never touched.
@MainActor @Observable
final class ProviderConnections {
    /// How old a list may be before it is listed again as Settings opens.
    static let staleAfter: TimeInterval = 24 * 60 * 60

    /// What is kept of each provider's key.
    private(set) var credentials: [ProviderPreset.ID: Credential] = [:]
    /// The models each provider listed for its key when last asked.
    private(set) var listed: [ProviderPreset.ID: ListedModels] = [:]
    /// Why the last check of a provider's key didn't list its models, until a check does or Keeptide quits; or that
    /// its key is gone, when replacing it removed the old key without keeping the new one.
    private(set) var failures: [ProviderPreset.ID: ConnectionFailure] = [:]
    /// The providers whose key is being kept or removed.
    private(set) var changing: Set<ProviderPreset.ID> = []
    /// The keys whose checks are under way, among them keys since replaced or removed.
    private var checks: Set<Credential> = []
    /// How many changes to each provider's key have begun, so that a check can tell whether one began since it did.
    @ObservationIgnored private var changes: [ProviderPreset.ID: Int] = [:]

    /// The services these connections were made with, when made for a launch or an environment a test made.
    @ObservationIgnored private(set) var services: CloudServices?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keys: KeychainCredentialStore
    @ObservationIgnored private let list: ModelLister
    /// What sends the requests a person makes, for a launch that sends any.
    @ObservationIgnored private let requests: ModelClient?
    @ObservationIgnored private let now: () -> Date

    /// Keeps what it keeps in `defaults`, the app's own preferences or a test's suite, and keys in `keys`; lists
    /// models with `list`.
    init(defaults: UserDefaults, keys: KeychainCredentialStore, list: @escaping ModelLister,
         requests: ModelClient? = nil, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.keys = keys
        self.list = list
        self.requests = requests
        self.now = now
        for provider in ProviderPreset.all.map(\.id) {
            guard let credential = Self.credential(of: provider, in: defaults) else { continue }
            credentials[provider] = credential
            listed[provider] = Self.listed(for: credential, in: defaults)
        }
    }

    /// Connections kept in `defaults`, which keep keys, list models and send a person's requests as `services` say:
    /// in the Mac's keychain and with the providers themselves, or in memory and with none, or with synthetic providers
    /// in a Debug build.
    convenience init(defaults: UserDefaults, services: CloudServices) {
        switch services {
        case .system:
            // One client lists models and sends the requests a person makes.
            let client = ModelClient()
            self.init(defaults: defaults, keys: KeychainCredentialStore(keychain: SystemKeychain()),
                      list: Self.lister(client: client), requests: client)
        case .inMemory(let synthetic):
            self.init(defaults: defaults, keys: KeychainCredentialStore(keychain: MemoryKeychain()),
                      list: Self.inMemoryLister(synthetic: synthetic),
                      requests: Self.inMemoryRequests(synthetic: synthetic))
        }
        self.services = services
    }

    /// What sends the requests a person makes from connections kept in memory: synthetic providers on this Mac, when
    /// `synthetic` and the build is a Debug one, or else nothing.
    nonisolated private static func inMemoryRequests(synthetic: Bool) -> ModelClient? {
        #if DEBUG
        if synthetic { return ModelClient(protocolClasses: [SyntheticModelService.self]) }
        #endif
        return nil
    }

    /// Whether the keys are kept in memory rather than in the Mac's keychain.
    var keepsKeysInMemory: Bool {
        keys.keychain is MemoryKeychain
    }

    /// The providers whose key, as it is now, is being checked.
    var checking: Set<ProviderPreset.ID> {
        Set(credentials.filter { checks.contains($0.value) }.keys)
    }

    /// The engine a request a person makes goes to `model` with: their `prompts` and `preferredLanguages`, and the
    /// provider's key, read as the request is sent, and only while it is still the key the provider had as the engine
    /// was made; `countRequest` hears what each request it answers cost. Nil for a launch that sends no requests: one
    /// for tests or a manual check, unless a Debug build's UI test asks for synthetic providers.
    func engine(for model: CatalogModel, prompts: CloudPrompts, preferredLanguages: [Locale.Language],
                languages: @escaping @Sendable () async -> [Locale.Language],
                countRequest: @escaping @Sendable (Double?) -> Void) -> CloudEngine? {
        guard let requests else { return nil }
        let provider = model.provider
        let credential = credentials[provider]
        let began = changesBegun(to: provider)
        return CloudEngine(model: model, prompts: prompts, preferredLanguages: preferredLanguages,
                           key: { [self] in try await key(for: provider, keptAs: credential, since: began) },
                           client: requests, languages: languages, countRequest: countRequest)
    }

    /// Why a request to `provider` can't go when it has no key.
    nonisolated static func noKey(for provider: ProviderPreset.ID) -> GenerationError {
        GenerationError(kind: .keyUnavailable, message: "Add an API key for \(provider.displayName) in Settings › AI.")
    }

    /// Why a request to `provider` didn't go when its key was replaced or removed after the request was decided on.
    nonisolated static func keyChanged(_ provider: ProviderPreset.ID) -> GenerationError {
        GenerationError(kind: .keyChanged, message: "The \(provider.displayName) API key changed. Try again.")
    }

    /// Why a request to `provider` can't go from a launch that reaches no provider.
    nonisolated static func cantReach(_ provider: ProviderPreset.ID) -> GenerationError {
        GenerationError(kind: .network, message: "Can't reach \(provider.host).")
    }

    /// How many changes to `provider`'s key have begun since Keeptide opened: keeping, replacing or removing it. What a
    /// person decided under its key is kept only while this is as it was.
    func changesBegun(to provider: ProviderPreset.ID) -> Int {
        changes[provider, default: 0]
    }

    /// Lists `provider`'s models with `key`, which isn't kept: whether the provider takes a key, before it is kept.
    /// A key that can't be `provider`'s isn't sent, nor one whose connecting was cancelled before it was.
    func connect(_ key: APIKey, to provider: ProviderPreset.ID) async throws -> ProviderListing {
        try key.check(for: provider)
        try Task.checkCancellation()
        let models = try await list(provider, key)
        return ProviderListing(key: key, provider: provider, models: models, listed: now())
    }

    /// Keeps the key of `listing` as its provider's, in place of the key it has, with the models listed for it.
    func keep(_ listing: ProviderListing) async throws -> Credential {
        try await keep(listing.key, for: listing.provider, listed: (listing.models, listing.listed))
    }

    /// Keeps `key` as `provider`'s, in place of the key it has, without any models.
    func keep(_ key: APIKey, for provider: ProviderPreset.ID) async throws -> Credential {
        try await keep(key, for: provider, listed: nil)
    }

    /// Whether `refresh` checks `provider`'s key now: it has one, which isn't being changed or checked already.
    func canRefresh(_ provider: ProviderPreset.ID) -> Bool {
        guard let credential = credentials[provider] else { return false }
        return !changing.contains(provider) && !checks.contains(credential)
    }

    /// `provider`'s key, read from the keychain as a request to it is about to be sent, and checked as one of its keys.
    /// Throws `GenerationError` with `.keyUnavailable`, saying why, when it has none, the keychain doesn't give it, or
    /// the item holds a key that isn't the provider's; with `.keyChanged` when the key was replaced or removed
    /// meanwhile.
    func key(for provider: ProviderPreset.ID) async throws -> APIKey {
        guard let credential = credentials[provider] else {
            throw Self.noKey(for: provider)
        }
        let began = changes[provider, default: 0]
        let key: APIKey
        do {
            key = try await keys.key(for: credential)
            try key.check(for: provider)
        } catch let error as CredentialError {
            throw GenerationError(kind: .keyUnavailable, message: error.reasonForRequest(to: provider))
        }
        guard changes[provider, default: 0] == began, !changing.contains(provider), credentials[provider] == credential
        else {
            throw Self.keyChanged(provider)
        }
        return key
    }

    /// `provider`'s key, as `key(for:)` reads it, while it is still `credential` and no change to it began since
    /// `began` had: what a person decided on under one key never goes with another.
    private func key(for provider: ProviderPreset.ID, keptAs credential: Credential?, since began: Int)
        async throws -> APIKey {
        guard credentials[provider] == credential, changes[provider, default: 0] == began else {
            throw Self.keyChanged(provider)
        }
        return try await key(for: provider)
    }

    /// Lists `provider`'s models again with its key. A whole list takes the place of the one kept; otherwise the one
    /// kept stays, and why is said until a check succeeds. A provider without a key, or whose key is being changed,
    /// isn't checked, nor a key already being checked. The key is sent only if it is the provider's and no change to
    /// it began since the check did; a check that is cancelled, or during which such a change began, changes nothing.
    func refresh(_ provider: ProviderPreset.ID) async {
        guard canRefresh(provider), !Task.isCancelled, let credential = credentials[provider] else { return }
        checks.insert(credential)
        defer { checks.remove(credential) }
        let began = changes[provider, default: 0]
        let outcome: Result<[RemoteModel], ConnectionFailure>
        do {
            let key = try await keys.key(for: credential)
            try Task.checkCancellation()
            try key.check(for: provider)
            guard changes[provider, default: 0] == began else { return }
            outcome = .success(try await list(provider, key))
        } catch let error as CredentialError {
            outcome = .failure(.key(error))
        } catch let error as GenerationError {
            outcome = .failure(.listing(error))
        } catch is CancellationError {
            return
        } catch {
            outcome = .failure(.listing(.interrupted))
        }
        guard !Task.isCancelled, changes[provider, default: 0] == began else { return }
        switch outcome {
        case .success(let models):
            failures[provider] = nil
            setListed(ListedModels(credential: credential.id, models: models, checked: now()), for: provider)
        case .failure(let failure):
            failures[provider] = failure
        }
    }

    /// Lists again, as Settings opens, the models of each provider with a key whose list is a day old or more, or
    /// wasn't listed; Keeptide doesn't list them on a schedule. A list checked later than now, as by a clock set back,
    /// is old. A key that couldn't be read isn't read again until a person checks it, so that the keychain doesn't ask
    /// again each time.
    func refreshStale() async {
        let stale = ProviderPreset.all.map(\.id).filter { provider in
            guard credentials[provider] != nil else { return false }
            if case .key? = failures[provider] { return false }
            guard let checked = listed[provider]?.checked else { return true }
            let age = now().timeIntervalSince(checked)
            return age >= Self.staleAfter || age < 0
        }
        await withTaskGroup(of: Void.self) { group in
            for provider in stale {
                group.addTask { await self.refresh(provider) }
            }
        }
    }

    /// Removes `provider`'s key from the keychain, and then all that is kept of it. A key already gone from the
    /// keychain is removed all the same; one the keychain won't remove keeps all of it, to be removed again.
    func remove(_ provider: ProviderPreset.ID) async throws {
        try beginChange(of: provider)
        defer { changing.remove(provider) }
        guard let credential = credentials[provider] else { return }
        try await keys.remove(credential)
        credentials[provider] = nil
        defaults.removeObject(forKey: Self.credentialKey(provider))
        failures[provider] = nil
        setListed(nil, for: provider)
    }

    /// Lists a provider's models through `client`: each provider's at its own address, with the key as it takes one.
    nonisolated static func lister(client: ModelClient) -> ModelLister {
        { provider, key in
            switch provider {
            case .anthropic: try await AnthropicModels.list(by: client, key: key)
            case .openAI: try await OpenAIModels.list(by: client, key: key)
            }
        }
    }

    /// Keeps `key` as `provider`'s, with the models listed for it and when, or none. A key for a provider that has one
    /// replaces it; so does one for a provider whose key can't be read but names its keychain item, so that the item
    /// isn't left behind. When the keychain doesn't keep the key, nothing else changes, unless the old key was removed
    /// before: then it is said to be gone, and the models listed for it are no longer kept.
    private func keep(_ key: APIKey, for provider: ProviderPreset.ID,
                      listed models: (models: [RemoteModel], listed: Date)?) async throws -> Credential {
        try beginChange(of: provider)
        defer { changing.remove(provider) }
        let replaced = credentials[provider] ?? orphan(of: provider)
        let credential: Credential
        do {
            credential = if let replaced {
                try await keys.replace(replaced, with: key)
            } else {
                try await keys.save(key, for: provider)
            }
        } catch CredentialError.notSaved(_, let status) where credentials[provider] != nil {
            failures[provider] = .key(.missing(provider))
            setListed(nil, for: provider)
            throw CredentialError.notSaved(provider, status)
        }
        credentials[provider] = credential
        if let data = try? JSONEncoder().encode(credential) {
            defaults.set(data, forKey: Self.credentialKey(provider))
        }
        failures[provider] = nil
        setListed(models.map { ListedModels(credential: credential.id, models: $0.models, checked: $0.listed) },
                  for: provider)
        return credential
    }

    /// What can be told of a key for `provider` that is kept but can't be read: the identifier of its keychain item,
    /// when that can be read and isn't another provider's.
    private func orphan(of provider: ProviderPreset.ID) -> Credential? {
        guard let data = defaults.data(forKey: Self.credentialKey(provider)),
              let id = (try? JSONDecoder().decode(StoredIdentifier.self, from: data))?.id,
              !credentials.values.contains(where: { $0.id == id }) else { return nil }
        return Credential(id: id, provider: provider, lastFour: "", added: now())
    }

    /// Begins a change to `provider`'s key, unless one is under way.
    private func beginChange(of provider: ProviderPreset.ID) throws {
        guard changing.insert(provider).inserted else { throw KeyChangeError.busy }
        changes[provider, default: 0] += 1
    }

    private func setListed(_ models: ListedModels?, for provider: ProviderPreset.ID) {
        listed[provider] = models
        if let models, let data = try? JSONEncoder().encode(StoredList(models)) {
            defaults.set(data, forKey: Self.listKey(provider))
        } else {
            defaults.removeObject(forKey: Self.listKey(provider))
        }
    }

    private static func credentialKey(_ provider: ProviderPreset.ID) -> String {
        "cloudModels.\(provider.rawValue).credential"
    }

    private static func listKey(_ provider: ProviderPreset.ID) -> String {
        "cloudModels.\(provider.rawValue).models"
    }

    /// What is kept of `provider`'s key, if it can be read and is that provider's.
    private static func credential(of provider: ProviderPreset.ID, in defaults: UserDefaults) -> Credential? {
        guard let data = defaults.data(forKey: credentialKey(provider)),
              let credential = try? JSONDecoder().decode(Credential.self, from: data),
              credential.provider == provider else { return nil }
        return credential
    }

    /// The models kept for `credential`, if they were listed for it.
    private static func listed(for credential: Credential, in defaults: UserDefaults) -> ListedModels? {
        guard let data = defaults.data(forKey: listKey(credential.provider)),
              let stored = try? JSONDecoder().decode(StoredList.self, from: data),
              stored.credential == credential.id else { return nil }
        return ListedModels(credential: stored.credential, models: stored.models.map(\.model),
                            checked: stored.checked)
    }
}

/// The identifier of a key's keychain item, read from what is kept of a key when nothing else of it can be.
private struct StoredIdentifier: Decodable {
    let id: UUID
}

/// A list of models as the preferences keep it. Each model is read on its own, and one that can't be read is left
/// out; a list none of whose models can be read isn't read, so that the models are listed again.
private struct StoredList: Codable {
    let credential: UUID
    let checked: Date
    let models: [StoredModel]

    init(_ listed: ListedModels) {
        credential = listed.credential
        checked = listed.checked
        models = listed.models.map(StoredModel.init)
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        credential = try fields.decode(UUID.self, forKey: .credential)
        checked = try fields.decode(Date.self, forKey: .checked)
        let stored = try fields.decode([Lenient<StoredModel>].self, forKey: .models)
        models = stored.compactMap(\.value)
        guard !models.isEmpty || stored.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .models, in: fields, debugDescription: "No model read")
        }
    }
}

/// A model as the preferences keep it: what its provider said of it. Only its identifier must be read; anything else
/// that can't be is unknown. A way of thinking or an effort this version doesn't know is left out, and a lifecycle it
/// doesn't know is unknown.
private struct StoredModel: Codable {
    var id: String
    var displayName: String?
    var created: Date?
    var maxInputTokens: Int?
    var maxOutputTokens: Int?
    var readsImages: Bool?
    var thinkingTypes: [String]?
    var efforts: [String]?
    var lifecycle: String?
    var shutDown: Date?

    init(_ model: RemoteModel) {
        id = model.id
        displayName = model.displayName
        created = model.created
        maxInputTokens = model.maxInputTokens
        maxOutputTokens = model.maxOutputTokens
        readsImages = model.readsImages
        thinkingTypes = model.thinkingTypes?.map(\.rawValue).sorted()
        efforts = model.efforts?.map(\.rawValue).sorted()
        lifecycle = model.lifecycle?.rawValue
        shutDown = model.shutDown
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        guard !id.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: fields, debugDescription: "No identifier")
        }
        displayName = try? fields.decodeIfPresent(String.self, forKey: .displayName)
        created = try? fields.decodeIfPresent(Date.self, forKey: .created)
        maxInputTokens = try? fields.decodeIfPresent(Int.self, forKey: .maxInputTokens)
        maxOutputTokens = try? fields.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
        readsImages = try? fields.decodeIfPresent(Bool.self, forKey: .readsImages)
        thinkingTypes = try? fields.decodeIfPresent([String].self, forKey: .thinkingTypes)
        efforts = try? fields.decodeIfPresent([String].self, forKey: .efforts)
        lifecycle = try? fields.decodeIfPresent(String.self, forKey: .lifecycle)
        shutDown = try? fields.decodeIfPresent(Date.self, forKey: .shutDown)
    }

    var model: RemoteModel {
        RemoteModel(id: id, displayName: displayName, created: created, maxInputTokens: maxInputTokens,
                    maxOutputTokens: maxOutputTokens, readsImages: readsImages,
                    thinkingTypes: thinkingTypes.map { Set($0.compactMap(ModelRequest.Thinking.init(rawValue:))) },
                    efforts: efforts.map { Set($0.compactMap(ModelRequest.Effort.init(rawValue:))) },
                    lifecycle: lifecycle.flatMap(RemoteModel.Lifecycle.init(rawValue:)), shutDown: shutDown)
    }
}
