import Foundation

/// The models a person can choose for a task from one provider, as Settings' model menu shows them: the one recommended
/// for the task, then every model by series, newest first, each with what a person should know of it.
struct ModelMenu: Equatable, Sendable {
    /// A model as the menu shows it.
    struct Item: Equatable, Sendable, Identifiable {
        /// The model's identifier, which a choice keeps.
        let id: String
        /// The model's name, with what a person should know of it, such as "Claude Sonnet 5 (Retiring Dec 1)".
        let title: String
        /// Whether it can be chosen: not a model that doesn't read images, for text in an image, nor a choice the menu
        /// doesn't offer once the models are listed.
        let isEnabled: Bool
        /// Why it can't be chosen.
        let help: String?
    }

    /// A series of models, such as Claude's Haiku models, newest first.
    struct Series: Equatable, Sendable {
        let name: String
        let items: [Item]
    }

    /// The model recommended for the task, or suggested in its place; nil when the list has neither.
    let recommended: Item?
    /// Every model the menu offers, by series: the catalog's series in its order, then the others by name, then the
    /// models of no series.
    let series: [Series]
    /// The model chosen, when the menu doesn't offer it: gone, or not one for this. Before the models are listed, any
    /// model chosen but one added by hand, as it is.
    let missingChoice: Item?

    /// The menu for `task` of the models `provider` listed, or nil before they are listed, and of those a person added
    /// by hand, as they are `now`, with `chosen` the model a person chose. `catalog` is Keeptide's, unless a test gives
    /// another.
    init(listed: [RemoteModel]?, from provider: ProviderPreset.ID, addedByHand manual: [String] = [],
         for task: DerivedTextOperation, chosen: String? = nil, now: Date,
         catalog: [CatalogEntry] = ModelCatalog.entries) {
        let byHand = Set(manual.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        // A model listed twice is listed once, as first listed, before the catalog judges it.
        var seen: Set<String> = []
        let models = ModelCatalog.models(listed: (listed ?? []).filter { seen.insert($0.id).inserted }, from: provider,
                                         addedByHand: manual, now: now, catalog: catalog)
        let known = catalog.filter { $0.provider == provider }
        let offered = models.filter { model in
            byHand.contains(model.id) || known.contains { $0.names(model.id) } || !Self.isForOtherWork(model)
        }
        let lineages = Dictionary(uniqueKeysWithValues: offered.map {
            ($0.id, ModelCatalog.lineage(of: $0.id, provider: provider))
        })
        // A name more than one model goes by is told apart by their identifiers.
        let uses = offered.reduce(into: [String: Int]()) { uses, model in uses[model.displayName, default: 0] += 1 }
        let item = { (model: CatalogModel, first: String?) in
            Self.item(model, for: task, first: first, withID: uses[model.displayName, default: 0] > 1, now: now)
        }

        recommended = offered.first { $0.recommendedFor.contains(task) }.map { model in
            item(model, model.suggestedFor.contains(task) ? "Suggested" : "Recommended")
        }
        var grouped: [String: [CatalogModel]] = [:]
        var unnamed: [CatalogModel] = []
        for model in offered {
            if let series = lineages[model.id]??.series {
                grouped[series, default: []].append(model)
            } else {
                unnamed.append(model)
            }
        }
        let order = Self.series(of: known)
        let seriesNames = order.filter { grouped[$0] != nil } + grouped.keys.filter { !order.contains($0) }.sorted()
        var series = seriesNames.map { name in
            Series(name: name.prefix(1).uppercased() + name.dropFirst(),
                   items: Self.newestFirst(grouped[name] ?? [], lineages: lineages).map { item($0, nil) })
        }
        if !unnamed.isEmpty {
            series.append(Series(name: "Other Models",
                                 items: unnamed.sorted(by: Self.madeLater).map { item($0, nil) }))
        }
        self.series = series
        missingChoice = chosen.flatMap { id in
            guard !offered.contains(where: { $0.id == id }) else { return nil }
            let name = models.first { $0.id == id }?.displayName ?? known.first { $0.id == id }?.displayName ?? id
            guard listed != nil else { return Item(id: id, title: name, isEnabled: true, help: nil) }
            let note = models.contains { $0.id == id } ? "Not supported" : "No longer available"
            return Item(id: id, title: "\(name) (\(note))", isEnabled: false, help: "Choose another model.")
        }
    }

    /// The model chosen for `task` from `provider`, shaped as the catalog says requests to it are, while the task's menu
    /// offers it: one the provider's list has, or before the list is had, the one chosen; and for text in an image,
    /// one that may read images. Nil without a choice, or for one the menu doesn't offer. Settings and the requests a
    /// task sends both go by it.
    static func model(chosen: String?, for task: DerivedTextOperation, from provider: ProviderPreset.ID,
                      listed: [RemoteModel]?, now: Date,
                      catalog: [CatalogEntry] = ModelCatalog.entries) -> CatalogModel? {
        guard let chosen else { return nil }
        let menu = ModelMenu(listed: listed, from: provider, for: task, chosen: chosen, now: now, catalog: catalog)
        guard menu.item(for: chosen)?.isEnabled == true,
              let model = ModelCatalog.models(listed: listed ?? [], from: provider, addedByHand: [chosen], now: now,
                                              catalog: catalog).first(where: { $0.id == chosen }) else { return nil }
        // Before the list is had, the menu offers the model chosen whatever it reads; the catalog may know it reads no
        // images.
        return task == .extractText && model.readsImages == false ? nil : model
    }

    /// Why `model(chosen:for:from:listed:now:catalog:)` gives no model, as a person who asked for `task` is told: none
    /// was chosen; the provider no longer lists the one chosen, or it is past its shut-down; for the text in an image,
    /// it doesn't read images; or the menu doesn't offer it for other reasons, as one made for other work.
    static func unavailable(chosen: String?, for task: DerivedTextOperation, from provider: ProviderPreset.ID,
                            listed: [RemoteModel]?, now: Date,
                            catalog: [CatalogEntry] = ModelCatalog.entries) -> GenerationError {
        guard let chosen else {
            return GenerationError(kind: .modelUnavailable,
                                   message: "Choose which \(provider.displayName) model to use in Settings › AI.")
        }
        // Before the list is had, the model chosen is taken as it is.
        let model = ModelCatalog.models(listed: listed ?? [], from: provider,
                                        addedByHand: listed == nil ? [chosen] : [], now: now, catalog: catalog)
            .first { $0.id == chosen }
        // Named as the menu names the choice it doesn't offer.
        let name = model?.displayName ?? catalog.first { $0.provider == provider && $0.id == chosen }?.displayName
            ?? chosen
        let why = if model == nil {
            "is no longer available"
        } else if task == .extractText, model?.readsImages == false {
            "doesn't read images"
        } else {
            "isn't supported"
        }
        return GenerationError(kind: .modelUnavailable,
                               message: "\(name) \(why). Choose another model in Settings › AI.")
    }

    /// The item the model `id` is shown as: the one recommended, one of a series, or the choice the menu doesn't
    /// offer.
    func item(for id: String) -> Item? {
        if let recommended, recommended.id == id { return recommended }
        for series in series {
            if let item = series.items.first(where: { $0.id == id }) { return item }
        }
        return missingChoice?.id == id ? missingChoice : nil
    }

    /// The words of an OpenAI model's name that say it is made for other work than writing text for a plain request:
    /// images, video, speech, embeddings, live audio, search and research, moderation, old completions, a computer.
    private static let otherWork: Set<String> = [
        "image", "dall", "sora", "embedding", "tts", "whisper", "transcribe", "audio", "realtime", "search",
        "research", "moderation", "babbage", "davinci", "instruct", "computer",
    ]

    /// Whether `model` is one of OpenAI's made for other work, which its list has beside those that write text: by
    /// its name, or a fine-tune's by the name of the model it was made from.
    private static func isForOtherWork(_ model: CatalogModel) -> Bool {
        guard model.provider == .openAI else { return false }
        let parts = model.id.lowercased().split(separator: ":", omittingEmptySubsequences: false)
        let name = parts.first == "ft" && parts.count > 1 ? parts[1] : model.id.lowercased()[...]
        return name.split(separator: "-").contains { otherWork.contains(String($0)) }
    }

    /// The series of the catalog's models, in its order.
    private static func series(of catalog: [CatalogEntry]) -> [String] {
        var series: [String] = []
        for entry in catalog {
            if let name = ModelCatalog.lineage(of: entry.id, provider: entry.provider)?.series,
               !series.contains(name) {
                series.append(name)
            }
        }
        return series
    }

    /// `models` of one series, newest first: the highest version, then the model before its dated snapshots, then the
    /// one made last, then the snapshot dated last.
    private static func newestFirst(
        _ models: [CatalogModel],
        lineages: [String: (series: String, version: (Int, Int), dated: Bool)?]
    ) -> [CatalogModel] {
        func key(_ model: CatalogModel) -> (Int, Int, Int) {
            let lineage = lineages[model.id] ?? nil
            return (lineage?.version.0 ?? 0, lineage?.version.1 ?? 0, lineage?.dated == false ? 1 : 0)
        }
        return models.sorted { first, second in
            if key(first) != key(second) { return key(first) > key(second) }
            let one = first.created ?? .distantPast
            let other = second.created ?? .distantPast
            return one != other ? one > other : first.id > second.id
        }
    }

    /// Whether `first` was made after `second`, a model whose date isn't known counting as the oldest; by identifier
    /// when that doesn't tell them apart.
    private static func madeLater(_ first: CatalogModel, _ second: CatalogModel) -> Bool {
        let one = first.created ?? .distantPast
        let other = second.created ?? .distantPast
        return one != other ? one > other : first.id < second.id
    }

    /// `model` as the menu shows it for `task`: its name, then `first`, a note that comes before the others, its
    /// identifier when `withID`, and what a person should know of it, the most pressing first.
    private static func item(_ model: CatalogModel, for task: DerivedTextOperation, first: String?, withID: Bool,
                             now: Date) -> Item {
        let readsNoImages = task == .extractText && model.readsImages == false
        var notes = first.map { [$0] } ?? []
        if withID { notes.append(model.id) }
        if let shutDown = model.shutDown {
            notes.append("Retiring \(day(shutDown, now: now))")
        } else if model.lifecycle == .deprecated {
            notes.append("Retiring")
        }
        if model.addedByHand { notes.append("Added manually") }
        if readsNoImages {
            notes.append("Can't read images")
        } else if task == .extractText, model.readsImages == nil {
            notes.append("Images untested")
        }
        // Each note after the first begins in lower case, but an identifier is as it is.
        let said = notes.enumerated().map { index, note in
            index == 0 || (withID && note == model.id) ? note : note.prefix(1).lowercased() + note.dropFirst()
        }
        return Item(id: model.id,
                    title: said.isEmpty ? model.displayName : "\(model.displayName) (\(said.joined(separator: ", ")))",
                    isEnabled: !readsNoImages, help: readsNoImages ? "This model doesn't accept images." : nil)
    }

    /// The day of `date` in UTC, as a provider gives a shut-down, such as "Dec 1", with its year when that isn't the
    /// year of `now`.
    private static func day(_ date: Date, now: Date) -> String {
        let utc = TimeZone(identifier: "UTC") ?? .gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US"), calendar: calendar, timeZone: utc)
            .month(.abbreviated).day()
        let thisYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return date.formatted(thisYear ? style : style.year())
    }
}
