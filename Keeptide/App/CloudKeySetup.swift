import Foundation
import Observation

/// How a provider's connection stands, as Settings › AI says it: what kind of state it is, a few words for the
/// provider's row, the whole of what went wrong, if anything did, for its sheet, and the models its key last listed.
struct ConnectionStatus: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case notSetUp
        /// Its key is being kept, removed or checked.
        case busy
        case connected
        case notChecked
        /// The key itself can't be used: it is gone, can't be read, or isn't the provider's.
        case keyProblem
        /// The provider didn't list its models with the key.
        case listingProblem
    }

    let kind: Kind
    let summary: String
    let problem: String?
    /// The models the key last listed and when, such as "9 models, checked 5 minutes ago", while they are kept, even
    /// when the last check failed.
    let models: String?

    /// How `provider`'s connection in `connections` stands `now`: not set up; its key being changed, before being
    /// checked; what went wrong when it was last checked; the models it listed and when; or not checked yet.
    @MainActor
    init(of provider: ProviderPreset.ID, in connections: ProviderConnections, now: Date) {
        let models = connections.listed[provider].map { listed in
            let count = ModelMenu(listed: listed.models, from: provider, for: .translate, now: now).series
                .reduce(0) { $0 + $1.items.count }
            let when = Self.relative.localizedString(for: min(listed.checked, now), relativeTo: now)
            return "\(count) \(count == 1 ? "model" : "models"), checked \(when)"
        }
        guard connections.credentials[provider] != nil else {
            self.init(kind: .notSetUp, summary: "Not Set Up", problem: nil, models: nil)
            return
        }
        if connections.changing.contains(provider) {
            self.init(kind: .busy, summary: "Updating…", problem: nil, models: models)
        } else if connections.checking.contains(provider) {
            self.init(kind: .busy, summary: "Checking…", problem: nil, models: models)
        } else if let failure = connections.failures[provider] {
            switch failure {
            case .key(.missing):
                self.init(kind: .keyProblem, summary: "Key Missing", problem: CredentialError.missing(provider).message,
                          models: models)
            case .key(.unreadable(_, let status)):
                self.init(kind: .keyProblem, summary: "Can't Read Key",
                          problem: CredentialError.unreadable(provider, status).message, models: models)
            case .key(let error):
                self.init(kind: .keyProblem, summary: "Can't Use Key", problem: error.message, models: models)
            case .listing(let error):
                self.init(kind: .listingProblem, summary: Self.summary(error, from: provider),
                          problem: Self.problem(error, from: provider), models: models)
            }
        } else if let models {
            self.init(kind: .connected, summary: "Connected, \(models)", problem: nil, models: models)
        } else {
            self.init(kind: .notChecked, summary: "Not Checked", problem: nil, models: nil)
        }
    }

    init(kind: Kind, summary: String, problem: String?, models: String?) {
        self.kind = kind
        self.summary = summary
        self.problem = problem
        self.models = models
    }

    /// What a provider's failure to list its models with a key is called in its row.
    static func summary(_ error: GenerationError, from provider: ProviderPreset.ID) -> String {
        switch error.kind {
        case .keyRejected: "Key Rejected"
        case .network: "Can't Reach \(provider.displayName)"
        case .regionUnavailable: "Not Available in Your Region"
        default: "Can't List Models"
        }
    }

    /// A provider's failure to list its models with a key, as Settings says it.
    static func problem(_ error: GenerationError, from provider: ProviderPreset.ID) -> String {
        switch error.kind {
        case .keyRejected:
            "\(provider.displayName) didn't accept this key."
        case .accessDenied:
            "This key can't list models. Check its permissions."
        case .network:
            "Can't reach \(provider.host). Check your connection."
        default:
            error.message
        }
    }

    /// How long ago something was, in words, such as "5 minutes ago" or "now".
    private static var relative: RelativeDateTimeFormatter {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        return formatter
    }
}

extension Credential {
    /// The day the key was added, such as "Nov 11, 2026", in the Gregorian calendar whatever the Mac's.
    var addedDay: String {
        added.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Locale(identifier: "en_US"),
                                         calendar: Calendar(identifier: .gregorian)))
    }
}

/// Adding a provider's API key, as Settings' Add API Key sheet does, or replacing one, as its Replace Key… sheet
/// does: the key pasted and checked, the provider it is for, whether the provider takes it, the models to use for each
/// task and whether to use them by default, and keeping it. A key goes to a provider only once its beginning says
/// which one for certain, or a person chose the provider, or pressed Connect; nothing is kept, and nothing a person
/// chose changes, until they press Done. While the key is being kept, neither it nor its provider changes.
@MainActor @Observable
final class KeySetupModel: Identifiable {
    /// Where connecting to the provider with the key stands.
    enum Connection: Equatable, Sendable {
        case idle
        case connecting
        /// The provider took the key and listed this many models a person can choose.
        case connected(models: Int)
        /// What went wrong, as a person reads it.
        case failed(String)
    }

    /// The key as pasted or typed, which is checked and, when it may be sent, connected with as it changes, though not
    /// as only the spaces and line breaks around it change. While the key is being kept it doesn't change, so Settings
    /// disables the field then, and the provider's picker.
    var pasted: String {
        get { typed }
        set {
            guard !isSaving else { return }
            let changed = Self.trimmed(newValue) != Self.trimmed(typed)
            typed = newValue
            if changed { keyChanged() }
        }
    }
    /// The provider the key is for: the one a person chose, the one being replaced, or the one its beginning names.
    private(set) var provider: ProviderPreset.ID?
    /// Whether the provider was told from the key's beginning, rather than chosen.
    private(set) var providerIsGuessed = false
    /// The provider whose key this sheet replaces, which can't be changed.
    let replacing: ProviderPreset.ID?
    /// Why the key can't be used, as a person reads it; nil while it can, or while nothing is pasted.
    private(set) var keyProblem: String?
    private(set) var connection = Connection.idle
    /// The model each task uses, by its identifier: the one chosen already when the provider had a key and lists it
    /// again, or else the one recommended.
    var translationModel: String?
    var textRecognitionModel: String?
    /// Whether each task uses this provider by default once the key is kept: as it does now, for a provider that has
    /// a key; off, for one that doesn't, so that keeping a first key changes where no request goes.
    var useForTranslation = false
    var useForTextRecognition = false
    private(set) var isSaving = false
    /// Why the key wasn't kept, as a person reads it.
    private(set) var saveProblem: String?

    private var typed = ""
    private var key: APIKey?
    /// Whether a person chose the provider, or the sheet replaces its key.
    private var providerIsChosen = false
    /// What the provider listed with the key, once it took it.
    private var listing: ProviderListing?
    private var menus: [DerivedTextOperation: ModelMenu] = [:]
    @ObservationIgnored private let connections: ProviderConnections
    @ObservationIgnored private let preferences: CloudModelPreferences
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let pause: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var connecting: Task<Void, Never>?

    /// How long typing rests before the key is connected with.
    static let rest = Duration.milliseconds(500)

    /// A sheet adding a key, or replacing `replacing`'s, through `connections`, and choosing in `preferences`. `pause`
    /// waits the rest before connecting, unless a test waits otherwise.
    init(connections: ProviderConnections, preferences: CloudModelPreferences, replacing: ProviderPreset.ID? = nil,
         now: @escaping () -> Date = Date.init,
         pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.connections = connections
        self.preferences = preferences
        self.now = now
        self.pause = pause
        self.replacing = replacing
        provider = replacing
        providerIsChosen = replacing != nil
    }

    /// Chooses the provider the key is for, which a key that may be its is then connected with. A sheet replacing a
    /// provider's key keeps that provider.
    func choose(_ provider: ProviderPreset.ID) {
        guard replacing == nil, !isSaving, !(providerIsChosen && self.provider == provider) else { return }
        self.provider = provider
        providerIsChosen = true
        providerIsGuessed = false
        keyChanged()
    }

    /// Whether Connect is the way on: for a key that may be the provider's, while it isn't being connected with, as a
    /// key whose beginning doesn't name the provider for certain isn't by itself, or once connecting failed, to try
    /// again.
    var canConnect: Bool {
        key != nil && provider != nil && keyProblem == nil && (connection == .idle || isFailed)
    }

    /// Connects with the key as it is, at once, as Connect and Try Again ask.
    func connect() {
        guard canConnect else { return }
        startConnecting(afterRest: false)
    }

    /// Stops connecting, as the sheet closes without keeping the key.
    func cancel() {
        connecting?.cancel()
        if connection == .connecting { connection = .idle }
    }

    /// The menu of the models listed with the key for `task`, once the provider took it.
    func menu(for task: DerivedTextOperation) -> ModelMenu? {
        menus[task]
    }

    /// What keeping the key does to the key the provider has, if it has one.
    var replacement: String? {
        guard let provider, let kept = connections.credentials[provider] else { return nil }
        return "This replaces the \(provider.displayName) API key you added on \(kept.addedDay)."
    }

    /// Whether Done can keep the key: the provider took it, each task to use it by default has a model, and it isn't
    /// being kept already.
    var canSave: Bool {
        guard listing != nil, !isSaving else { return false }
        return !(useForTranslation && translationModel == nil)
            && !(useForTextRecognition && textRecognitionModel == nil)
    }

    /// Keeps the key, and then what was chosen when Done was pressed: the models for each task, and the tasks that
    /// use the provider by default. For a provider that had no key, what was chosen for an earlier key is forgotten
    /// before. Whether it was kept; if not, `saveProblem` says why, and nothing a person chose changes.
    func save() async -> Bool {
        guard canSave, let listing else { return false }
        let provider = listing.provider
        let choices = [(DerivedTextOperation.translate, translationModel, useForTranslation),
                       (.extractText, textRecognitionModel, useForTextRecognition)]
        isSaving = true
        defer { isSaving = false }
        saveProblem = nil
        let hadKey = connections.credentials[provider] != nil
        do {
            _ = try await connections.keep(listing)
        } catch {
            saveProblem = Self.saveProblem(error, provider: provider, replacing: hadKey)
            return false
        }
        if !hadKey { preferences.forget(provider) }
        for (task, model, use) in choices {
            preferences.setModel(model, for: task, from: provider)
            if use {
                preferences.setEngine(.cloud(provider), for: task)
            } else if preferences.engine(for: task) == .cloud(provider) {
                preferences.setEngine(.onThisMac, for: task)
            }
        }
        return true
    }

    /// Waits until the last connection begun has ended, cancelled or not, and any begun meanwhile, for whoever needs
    /// the outcome, such as a test.
    func connectionSettled() async {
        while let task = connecting {
            await task.value
            if connecting == task { return }
        }
    }

    private var isFailed: Bool {
        if case .failed = connection { return true }
        return false
    }

    /// Whether the key is connected with as it changes: its beginning names the provider for certain, or the
    /// provider was chosen.
    private var connectsByItself: Bool {
        guard let key, let provider else { return false }
        return providerIsChosen || Self.certainProvider(of: key) == provider
    }

    /// Checks the key as it now is, tells the provider from it unless one was chosen, and connects with it when it
    /// may be sent and its provider is certain.
    private func keyChanged() {
        cancel()
        connection = .idle
        listing = nil
        menus = [:]
        saveProblem = nil
        key = nil
        keyProblem = nil
        if !providerIsChosen {
            provider = nil
            providerIsGuessed = false
        }
        guard !Self.trimmed(pasted).isEmpty else { return }
        let key: APIKey
        do {
            key = try APIKey(pasted: pasted)
        } catch {
            keyProblem = Self.keyProblem(error, replacing: replacing)
            return
        }
        self.key = key
        if !providerIsChosen {
            provider = key.likelyProvider
            providerIsGuessed = provider != nil
        }
        guard let provider else { return }
        do {
            try key.check(for: provider)
        } catch {
            keyProblem = Self.keyProblem(error, replacing: replacing)
            return
        }
        if connectsByItself { startConnecting(afterRest: true) }
    }

    /// Connects with the key, after typing rests when `afterRest`. A connection that another takes the place of, or
    /// that is cancelled, changes nothing.
    private func startConnecting(afterRest: Bool) {
        guard let key, let provider else { return }
        connecting?.cancel()
        connection = .connecting
        let pause = pause
        let connections = connections
        connecting = Task { [weak self] in
            do {
                if afterRest { try await pause(Self.rest) }
                let listing = try await connections.connect(key, to: provider)
                guard !Task.isCancelled else { return }
                self?.connected(listing)
            } catch {
                guard !Task.isCancelled else { return }
                self?.connection = .failed(Self.problem(error, from: provider))
            }
        }
    }

    /// Takes what the provider listed with the key: the menus, the models chosen, and whether each task uses the
    /// provider by default, which start as they are for a provider that has a key.
    private func connected(_ listing: ProviderListing) {
        let provider = listing.provider
        let hasKey = connections.credentials[provider] != nil
        self.listing = listing
        for task in DerivedTextOperation.allCases {
            menus[task] = ModelMenu(listed: listing.models, from: provider, for: task, now: now())
        }
        func model(for task: DerivedTextOperation) -> String? {
            if hasKey, let chosen = preferences.model(for: task, from: provider),
               menus[task]?.item(for: chosen)?.isEnabled == true {
                return chosen
            }
            return menus[task]?.recommended?.id
        }
        translationModel = model(for: .translate)
        textRecognitionModel = model(for: .extractText)
        useForTranslation = hasKey && preferences.engine(for: .translate) == .cloud(provider)
        useForTextRecognition = hasKey && preferences.engine(for: .extractText) == .cloud(provider)
        connection = .connected(models: menus[.translate]?.series.reduce(0) { $0 + $1.items.count } ?? 0)
    }

    /// `error`, from connecting with a key, as a person reads it.
    private static func problem(_ error: any Error, from provider: ProviderPreset.ID) -> String {
        switch error {
        case let error as GenerationError: ConnectionStatus.problem(error, from: provider)
        case let error as CredentialError: error.message
        default: GenerationError.interrupted.message
        }
    }

    /// Why a pasted key can't be used, as a person reads it. A sheet replacing a provider's key says a key that is
    /// another provider's as such, since a provider can't be chosen there.
    private static func keyProblem(_ error: any Error, replacing: ProviderPreset.ID?) -> String? {
        guard let error = error as? CredentialError else { return nil }
        if case .otherProvidersKey(let other) = error, let replacing {
            return "This key is for \(other.displayName), not \(replacing.displayName)."
        }
        return error.message
    }

    /// Why the key wasn't kept, as a person reads it: when it was to replace the provider's, whether the earlier key
    /// is still there.
    private static func saveProblem(_ error: any Error, provider: ProviderPreset.ID, replacing: Bool) -> String {
        let name = provider.displayName
        switch error {
        case CredentialError.notRemoved where replacing:
            return "Keeptide couldn't replace the \(name) API key in your keychain. The earlier key is still there."
        case CredentialError.notSaved where replacing:
            return "Keeptide couldn't save the new \(name) API key in your keychain, and the earlier one was removed. "
                + "Try again."
        case let error as CredentialError:
            return error.message
        default:
            return "Keeptide couldn't save the \(name) API key. Try again."
        }
    }

    /// `text` without the spaces, line breaks and invisible characters around it, as a pasted key is read.
    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    }

    /// The provider a key's beginning names for certain: Anthropic's, or one of OpenAI's own kinds of key. A key that
    /// begins only "sk-" may be OpenAI's, but other providers write theirs alike.
    private static func certainProvider(of key: APIKey) -> ProviderPreset.ID? {
        if key.value.hasPrefix("sk-ant-") { return .anthropic }
        if key.value.hasPrefix("sk-proj-") || key.value.hasPrefix("sk-svcacct-") { return .openAI }
        return nil
    }
}
