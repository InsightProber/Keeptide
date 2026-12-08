import Foundation

/// An engine a person may choose for one request, as a With menu offers it: this Mac's, or a provider's.
struct RequestEngineOption: Equatable {
    let choice: EngineChoice
    /// As people see it: "On This Mac"; a cloud model by its name; or a provider by its own, where it has no model a
    /// request for the task can go to.
    let title: String
    /// Whether Settings › AI chose it for the task: a request goes to it unless a person chooses another.
    let isDefault: Bool
    /// Whether its model reads images: a cloud model that does reads an image's text and translates it in one request.
    var readsImages = false
    /// Why a request can't go to it, where one can't, as the request would say: what to set right in Settings › AI.
    var help: String? = nil

    /// The cloud model it names; nil for this Mac's.
    var cloudModel: String? {
        if case .cloud = choice { title } else { nil }
    }

    /// `current` as a With menu among `options` offers it. One it offers no more, as a provider whose key went since it
    /// was chosen for the clip, is named by its provider, with `reason` why it can't be reached, asked only then.
    static func offered(_ current: EngineChoice?, among options: [RequestEngineOption],
                        reason: (ProviderPreset.ID) -> String?) -> RequestEngineOption? {
        guard let current else { return nil }
        if let offered = options.first(where: { $0.choice == current }) { return offered }
        guard case .cloud(let provider) = current else { return nil }
        return RequestEngineOption(choice: current, title: provider.displayName, isDefault: false,
                                   help: reason(provider))
    }
}

/// Where a request a person makes for a clip goes, as the menu item that makes it says: the cloud models it sends the
/// clip's content to, in the order they get it, and why it can't go, where an engine it needs can't be reached.
struct RequestDestination: Equatable {
    var models: [String] = []
    var unavailable: String?
}

extension RequestDestination {
    /// Where a request for `operation` goes: to `maker`, the engine its requests go to, and for the translation of an
    /// image whose text must be read first, before that to `reader`, the engine that reads it, unless this Mac was
    /// chosen to translate the image (`translatesHere`), or a cloud model that reads images translates it, reading it in
    /// the same request. An engine it needs that can't be reached says why; a translator that can't ends the request
    /// before anything is read. These are the routes `DerivedTextCoordinator.translateText(inImage:to:keepingLineBreaks:
    /// recognizingWith:translatingWith:)` takes, with `readingAndTranslating(with:_:)`: a change there is a change here.
    init(_ operation: DerivedTextOperation, maker: RequestEngineOption?, reader: RequestEngineOption? = nil,
         translatesHere: Bool = false) {
        self.init(models: maker?.cloudModel.map { [$0] } ?? [], unavailable: maker?.help)
        guard operation == .translate, maker?.help == nil, !translatesHere, let reader, reader.cloudModel != nil else {
            return
        }
        if maker?.cloudModel != nil, maker?.readsImages == true { return }
        if let reason = reader.help {
            unavailable = reason
        } else if !models.contains(reader.title) {
            models.insert(reader.title, at: 0)
        }
    }
}

/// The engine each of a person's requests goes to, as Settings › AI chose it for the task: this Mac's own, or a cloud
/// model, made of the model chosen for the task, the person's prompts, and their key, read as a request is sent.
@MainActor
struct RequestEngines {
    let preferences: CloudModelPreferences
    let connections: ProviderConnections
    /// The languages translations can be made into, as the language menu lists them.
    let languages: @Sendable () async -> [Locale.Language]
    var preferredLanguages: () -> [String] = { Locale.preferredLanguages }
    /// The time a model's shut-down is judged by.
    var now: () -> Date = Date.init

    /// The engines a person may choose for one request for `task`, as its With menu lists them: this Mac's, then each
    /// provider with a key, by the model Settings chose for the task there, and the provider Settings chose for the
    /// task even without one. One a request can't go to says why.
    func choices(for task: DerivedTextOperation) -> [RequestEngineOption] {
        let chosen = preferences.engine(for: task)
        var options = [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: chosen == .onThisMac)]
        for preset in ProviderPreset.all
        where connections.credentials[preset.id] != nil || chosen == .cloud(preset.id) {
            let provider = preset.id
            let model = model(for: task, from: provider)
            let help: String? = switch model {
            case .success: nil
            case .failure(let reason): reason.message
            }
            let usable = try? model.get()
            options.append(RequestEngineOption(choice: .cloud(provider),
                                               title: usable?.displayName ?? provider.displayName,
                                               isDefault: chosen == .cloud(provider),
                                               readsImages: usable?.readsImages == true, help: help))
        }
        return options
    }

    /// Whether a person may choose an engine for `task` other than this Mac's, as `choices(for:)` would offer one: a
    /// provider has a key, or Settings chose a cloud model for the task. Cheap enough to ask each time the panel draws.
    func offersChoice(for task: DerivedTextOperation) -> Bool {
        preferences.engine(for: task) != .onThisMac
            || ProviderPreset.all.contains { connections.credentials[$0.id] != nil }
    }

    /// Where a request for `task` goes, as Settings chose: nil for this Mac's, or the cloud model chosen for it. Or
    /// why a request can't go to the one chosen, as `engine(for:)` says it. Whether the launch sends requests doesn't
    /// matter here, as nothing is sent.
    func destination(for task: DerivedTextOperation) -> Result<CatalogModel?, GenerationError> {
        guard case .cloud(let provider) = preferences.engine(for: task) else { return .success(nil) }
        return model(for: task, from: provider).map { $0 }
    }

    /// The engine a request for `task` goes to: nil for this Mac's, or the cloud model Settings chose for it. Or why
    /// the request can't go: the provider has no key; no model was chosen for the task, or one its menu doesn't offer;
    /// or the launch sends no requests: one for tests or a manual check, unless a Debug build's UI test asks for
    /// synthetic providers.
    func engine(for task: DerivedTextOperation) -> Result<CloudEngine?, GenerationError> {
        guard case .cloud(let provider) = preferences.engine(for: task) else { return .success(nil) }
        return engine(for: task, from: provider).map { $0 }
    }

    /// The engine a request for `task` goes to where a person chose `provider` for it, whatever Settings chose for the
    /// task: the model Settings chose for the task there. Or why the request can't go, as for the task's own engine.
    func engine(for task: DerivedTextOperation,
                from provider: ProviderPreset.ID) -> Result<CloudEngine, GenerationError> {
        model(for: task, from: provider).flatMap { model in
            let preferences = preferences
            let prompts = CloudPrompts(textRecognition: preferences.prompts.prompt(for: .textRecognition),
                                       translation: preferences.prompts.prompt(for: .translation))
            // A request is counted on the main actor once it is answered, dated then rather than by `now`, so that
            // the month's count follows the order the answers came in; one still on its way as Keeptide quits isn't
            // counted.
            guard let engine = connections.engine(
                for: model, prompts: prompts,
                preferredLanguages: preferredLanguages().map { Locale.Language(identifier: $0) }, languages: languages,
                countRequest: { cost in Task { @MainActor in preferences.record(cost: cost, at: Date()) } }) else {
                return .failure(ProviderConnections.cantReach(provider))
            }
            return .success(engine)
        }
    }

    /// The model a request for `task` goes to at `provider`: the one Settings chose for the task there, where the
    /// provider has a key and its menu offers that model. Or why a request can't go there.
    private func model(for task: DerivedTextOperation,
                       from provider: ProviderPreset.ID) -> Result<CatalogModel, GenerationError> {
        guard connections.credentials[provider] != nil else {
            return .failure(ProviderConnections.noKey(for: provider))
        }
        let chosen = preferences.model(for: task, from: provider)
        let listed = connections.listed[provider]?.models
        let date = now()
        guard let model = ModelMenu.model(chosen: chosen, for: task, from: provider, listed: listed, now: date) else {
            return .failure(ModelMenu.unavailable(chosen: chosen, for: task, from: provider, listed: listed, now: date))
        }
        return .success(model)
    }
}
