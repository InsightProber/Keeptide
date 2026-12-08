import Foundation
import Observation

/// Settings' Cloud Models section: a row for each provider, saying how its connection stands, and the sheets its
/// buttons open, all made from the app's one set of connections and choices.
@MainActor @Observable
final class CloudModelsSettings {
    /// A provider as its row shows it; how its connection stands is `status(of:)`, which the row reads as time passes.
    struct Row: Equatable, Identifiable {
        let provider: ProviderPreset.ID
        let name: String
        /// Whether the provider has a key, so that its row offers Edit… rather than Set Up….
        let hasKey: Bool
        var id: ProviderPreset.ID { provider }
    }

    /// An engine as a task's Engine menu offers it.
    struct EngineOption: Equatable, Identifiable {
        let choice: EngineChoice
        /// "On This Mac", or the provider and the model it would use for the task, as the model's menu names it among
        /// the provider's models: "Anthropic – Claude Haiku 5.5", "Anthropic – Claude Sonnet 5.5 (Can't read images)";
        /// "Anthropic – No Model" or "Anthropic – No Key" without one; and what is wrong with its key, if anything.
        let title: String
        /// Whether the menu lets it be chosen: this Mac always, and a provider once it has a key and a model chosen for
        /// the task that the provider's menu offers, as its default toggle needs.
        let isEnabled: Bool
        /// What to do so that it can be chosen, when it can't.
        let help: String?
        var id: EngineChoice { choice }

        init(choice: EngineChoice, title: String, isEnabled: Bool, help: String? = nil) {
            self.choice = choice
            self.title = title
            self.isEnabled = isEnabled
            self.help = help
        }
    }

    /// What a task's Engine menu shows: what it offers, and the engine the task uses.
    struct EngineMenuContent: Equatable {
        let options: [EngineOption]
        let current: EngineOption
    }

    /// A sheet the section shows over Settings.
    enum Sheet: Identifiable {
        case adding(KeySetupModel)
        case editing(KeyEditorModel)
        case prompts(PromptsEditor)

        var id: ObjectIdentifier {
            switch self {
            case .adding(let setup): ObjectIdentifier(setup)
            case .editing(let editor): ObjectIdentifier(editor)
            case .prompts(let editor): ObjectIdentifier(editor)
            }
        }
    }

    let connections: ProviderConnections
    let choices: CloudModelPreferences
    /// The sheet shown over Settings, if one is.
    var sheet: Sheet?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let preferredLanguages: () -> [String]

    /// The section for `connections` and `choices`, with the time from `now` and the Mac's languages, which the
    /// prompts' examples name, from `preferredLanguages`; a test gives its own.
    init(connections: ProviderConnections, choices: CloudModelPreferences, now: @escaping () -> Date = Date.init,
         preferredLanguages: @escaping () -> [String] = { Locale.preferredLanguages }) {
        self.connections = connections
        self.choices = choices
        self.now = now
        self.preferredLanguages = preferredLanguages
    }

    /// Each provider's row.
    var rows: [Row] {
        ProviderPreset.all.map { preset in
            Row(provider: preset.id, name: preset.displayName, hasKey: connections.credentials[preset.id] != nil)
        }
    }

    /// How `provider`'s connection stands now.
    func status(of provider: ProviderPreset.ID) -> ConnectionStatus {
        ConnectionStatus(of: provider, in: connections, now: now())
    }

    /// Shows the Add API Key sheet, as Add API Key… does, or as `provider`'s row's Set Up… does.
    func showAddingKey(for provider: ProviderPreset.ID? = nil) {
        sheet = .adding(addingKey(for: provider))
    }

    /// Shows the Edit sheet for `provider`'s key, as its row's Edit… does.
    func showEditing(_ provider: ProviderPreset.ID) {
        sheet = .editing(editing(provider))
    }

    /// The Add API Key sheet: for whichever provider the key pasted is for, or for `provider`, as its row's Set Up…
    /// opens it.
    func addingKey(for provider: ProviderPreset.ID? = nil) -> KeySetupModel {
        let setup = KeySetupModel(connections: connections, preferences: choices, now: now)
        if let provider { setup.choose(provider) }
        return setup
    }

    /// Shows the Prompts sheet, as Prompts… does, with examples that translate into `target`, the language
    /// translations are made in, when the page knows it, and lay out the text in an image as `keepsLineBreaks` says.
    func showPrompts(translatingInto target: Locale.Language?, keepsLineBreaks: Bool) {
        sheet = .prompts(prompts(translatingInto: target, keepsLineBreaks: keepsLineBreaks))
    }

    /// The Prompts sheet, with what is kept as it opens. Its examples are the requests that would go where Settings
    /// chose for each task, as it is chosen when an example shows.
    func prompts(translatingInto target: Locale.Language? = nil, keepsLineBreaks: Bool = true) -> PromptsEditor {
        let engines = RequestEngines(preferences: choices, connections: connections, languages: { [] },
                                     preferredLanguages: preferredLanguages, now: now)
        return PromptsEditor(store: choices.prompts,
                             preferredLanguages: preferredLanguages().map { Locale.Language(identifier: $0) },
                             target: target, keepsLineBreaks: keepsLineBreaks,
                             destinations: { engines.destination(for: $0) })
    }

    /// The Edit sheet for `provider`'s key, as its row's Edit… opens it.
    func editing(_ provider: ProviderPreset.ID) -> KeyEditorModel {
        KeyEditorModel(provider: provider, connections: connections, preferences: choices, now: now)
    }

    /// What `task`'s Engine menu offers: this Mac, then each provider with a key, and the engine the task uses if it is
    /// neither. Only this Mac until a provider has a key.
    func engines(for task: DerivedTextOperation) -> [EngineOption] {
        var options = [EngineOption(choice: .onThisMac, title: "On This Mac", isEnabled: true)]
        for preset in ProviderPreset.all where connections.credentials[preset.id] != nil {
            options.append(option(preset.id, for: task))
        }
        if case .cloud(let provider) = choices.engine(for: task),
           !options.contains(where: { $0.choice == .cloud(provider) }) {
            options.append(EngineOption(choice: .cloud(provider), title: "\(provider.displayName) – No Key",
                                        isEnabled: false,
                                        help: "Add an API key for \(provider.displayName) under Cloud Models."))
        }
        return options
    }

    /// The engine `task` uses, as its Engine menu names it.
    func engine(for task: DerivedTextOperation) -> EngineOption {
        current(in: engines(for: task), for: task)
    }

    /// `task`'s Engine menu, made once for the page to show, or nil while it would offer only this Mac, which the
    /// task's row then names.
    func engineMenu(for task: DerivedTextOperation) -> EngineMenuContent? {
        let options = engines(for: task)
        guard options.count > 1 else { return nil }
        return EngineMenuContent(options: options, current: current(in: options, for: task))
    }

    private func current(in options: [EngineOption], for task: DerivedTextOperation) -> EngineOption {
        options.first { $0.choice == choices.engine(for: task) } ?? options[0]
    }

    /// Makes `task` use `choice`, if its Engine menu lets it be chosen.
    func setEngine(_ choice: EngineChoice, for task: DerivedTextOperation) {
        guard engines(for: task).contains(where: { $0.choice == choice && $0.isEnabled }) else { return }
        choices.setEngine(choice, for: task)
    }

    /// `provider`, which has a key, as `task`'s Engine menu offers it, with the model it would use when one is chosen.
    /// The model is named as its menu names it among the provider's models, with what a person should know of it but
    /// not that it is the one recommended, or as the menu says why it can no longer be used. Whether it can be chosen
    /// is what its default toggle needs; a key that is missing, unreadable or rejected is said among the model's notes,
    /// as its row says it.
    private func option(_ provider: ProviderPreset.ID, for task: DerivedTextOperation) -> EngineOption {
        let editor = editing(provider)
        let menu = editor.menu(for: task)
        let chosen = editor.model(for: task)
        let model = chosen.map { chosen in
            (menu.series.flatMap(\.items).first { $0.id == chosen } ?? menu.item(for: chosen))?.title ?? chosen
        } ?? "No Model"
        // What is wrong with the key itself, as its row says it while no check is under way: gone, unreadable or of no
        // use, or rejected by the provider.
        let status = status(of: provider)
        let keyFailed = switch connections.failures[provider] {
        case .key?: true
        case .listing(let error)?: error.kind == .keyRejected
        case nil: false
        }
        let named = keyFailed && status.kind != .busy ? Self.noting(status.summary, in: model) : model
        let usable = editor.canBeDefault(for: task)
        let provided = provider.displayName
        let help: String? = if usable {
            nil
        } else if chosen == nil {
            "Choose \(provided)'s model for \(Self.name(task)) with Edit… under Cloud Models."
        } else {
            "Choose another of \(provided)'s models for \(Self.name(task)) with Edit… under Cloud Models."
        }
        return EngineOption(choice: .cloud(provider), title: "\(provided) – \(named)", isEnabled: usable, help: help)
    }

    /// `model`, as an Engine menu names a model, with `note` among its notes, as a model's menu adds a note after the
    /// first: "Claude Haiku 5.5 (Key rejected)", "Claude Sonnet 5.5 (Can't read images, key rejected)".
    private static func noting(_ note: String, in model: String) -> String {
        guard model.hasSuffix(")"), model.contains(" (") else {
            return "\(model) (\(note.prefix(1))\(note.dropFirst().lowercased()))"
        }
        return "\(model.dropLast()), \(note.lowercased()))"
    }

    /// A task as a sentence names it.
    private static func name(_ task: DerivedTextOperation) -> String {
        switch task {
        case .translate: "translation"
        case .extractText: "text recognition"
        }
    }

    /// What This month says of the requests made to cloud models in the month of now, by estimate.
    var usageSummary: String {
        Self.summary(of: choices.usage(asOf: now()))
    }

    /// Whether any request was counted this month, which Reset would forget.
    var hasUsage: Bool {
        choices.usage(asOf: now()).requests > 0
    }

    /// Counts this month from nothing, as This month's Reset does.
    func resetUsage() {
        choices.resetUsage()
    }

    /// Whether a person said not to be asked again about anything.
    var hasAnswers: Bool {
        choices.hasAnswers
    }

    /// Asks again before each kind of clip goes to each provider, as Reset Answers does.
    func resetAnswers() {
        choices.resetAnswers()
    }

    /// `usage` as This month says it: "No requests", "84 requests, about $0.12 (estimate)", "no cost" for requests
    /// priced at nothing, and how many of them the estimate covers when some prices aren't known.
    static func summary(of usage: CloudUsage) -> String {
        guard usage.requests > 0 else { return "No requests" }
        let english = Locale(identifier: "en_US")
        let requests = "\(usage.requests.formatted(.number.locale(english))) "
            + (usage.requests == 1 ? "request" : "requests")
        let priced = usage.requests - usage.unpriced
        guard priced > 0 else { return "\(requests), cost not known" }
        let cost = if usage.dollars == 0 {
            "no cost"
        } else if usage.dollars < 0.01 {
            "less than $0.01"
        } else {
            "about " + usage.dollars.formatted(.currency(code: "USD").locale(english))
        }
        let covered = usage.unpriced > 0 ? " for \(priced.formatted(.number.locale(english))) of them" : ""
        return "\(requests), \(cost)\(covered) (estimate)"
    }

    /// Lists again, as the section opens, the models of each provider whose list is a day old or more, or wasn't
    /// listed; nothing is listed on a schedule.
    func refreshStale() async {
        await connections.refreshStale()
    }
}
