import AppKit
import Carbon.HIToolbox
import Observation

/// What was made of the item the Library's detail shows, beside it: the text recognized in an image, or a translation
/// of a text or of the text in an image, one at a time. Opened by Item › Extract Text and Translate and the row's
/// menu, and closed with its close button, with Escape, or as the detail moves to another item. What it shows is
/// worked out as quick access works it out (`ResultColumnContents`).
@MainActor @Observable
final class LibraryResultColumn {
    /// What the column reads and acts through.
    struct Services {
        let derivedText: DerivedTextCoordinator
        /// Writes text to the clipboard as Keeptide's own copy, which capture skips; false where it couldn't.
        let copyText: @MainActor (String) -> Bool
        /// Saves text as a snippet of its own.
        let saveSnippet: @MainActor (String) async throws -> Void
        /// Whether recognized text keeps the image's line breaks, as Settings says.
        let keepsLineBreaks: @MainActor () -> Bool
        /// Says something to VoiceOver from the Library's window.
        let announce: @MainActor (String) -> Void
        /// The language Settings fixes translations in, if any, and the one last chosen from a language menu, by
        /// their codes, as quick access keeps them.
        let translationTargets: @MainActor () -> (fixed: String?, lastUsed: String?)
        /// Keeps a language chosen from a language menu as the last used one, for quick access too.
        let keepLastUsed: @MainActor (String) -> Void
        /// Opens Settings › AI, where a key is added again or another model chosen.
        let openAISettings: @MainActor () -> Void
        /// Opens a page of a provider's account in a browser, where credit is bought or a spending limit raised.
        let openAccountPage: @MainActor (URL) -> Void
        /// The engine a request for a task goes to, as Settings › AI chose it, made as it is asked for: nil for this
        /// Mac's, or why the request can't go. Without it, every request the library makes is made on this Mac.
        var requestEngine: (@MainActor (DerivedTextOperation) -> Result<(any ChosenEngine)?, GenerationError>)? = nil
        /// The engine a request for a task goes to where a person chose a provider for it, or why it can't go.
        var providerEngine: (@MainActor (DerivedTextOperation, ProviderPreset.ID)
            -> Result<any ChosenEngine, GenerationError>)? = nil
        /// The engines a person may choose for one request for a task, as a With menu lists them.
        var engineChoices: (@MainActor (DerivedTextOperation) -> [RequestEngineOption])? = nil
        /// Whether a person may choose an engine for a task other than this Mac's, as `engineChoices` would offer one:
        /// cheap enough to ask each time the column draws, which listing the engines isn't.
        var offersEngineChoice: (@MainActor (DerivedTextOperation) -> Bool)? = nil
    }

    static let copiedNoteDuration: Duration = .seconds(1.5)

    /// The item whose result the column shows; nil while it is closed.
    private(set) var ref: ContentRef?
    /// Which column shows: the text in an image, or a translation.
    private(set) var showing: ResultColumn?
    /// The line of the text in the image under the pointer, which the image marks; nil as the pointer leaves the text,
    /// and as the column closes or opens again.
    var hoveredLine: PointedLine?
    /// Whether the item is an image: its text is recognized before it is translated.
    private(set) var isImage = false
    /// The item's own text, for telling its language, where the detail has it.
    @ObservationIgnored private var itemText: String?
    /// What the store kept of the result shown, once it has said. Until it is what it said of `ref`, the column is
    /// still reading.
    private var kept: KeptResult?
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// Tells one opening of the column from the next, so that a read or a save that ends after the column closed leaves
    /// the next opening alone.
    @ObservationIgnored private var opening = UUID()
    /// The opening whose save is under way, if any: it saves once at a time.
    @ObservationIgnored private var savingOpening: UUID?
    /// Whether the column's result was copied just now: the column says so for a moment.
    private(set) var isCopied = false
    @ObservationIgnored private var copiedNote: Task<Void, Never>?
    /// What saving the column's result as a snippet came to, said beside its buttons until the column closes.
    private(set) var saveMessage: String?
    /// The results saved as snippets while the column was open: saving one again says it is there already.
    @ObservationIgnored private var savedTexts: Set<String> = []
    @ObservationIgnored private var endings = ResultColumnEndings()
    /// The engines a person chose for the item the detail shows, for its text and for its translation, with Use on
    /// This Mac or a With menu: its requests of the kind go to them, as Try Again's and another language's do, until
    /// the detail shows another item.
    private var chosenEngines: (item: ItemID, choices: [DerivedTextOperation: EngineChoice])?
    /// What the Library knows of the languages translations can be made in.
    let languages: TranslationLanguageState
    @ObservationIgnored private let services: @MainActor () -> Services?
    /// This Mac's clock, which says whether the time a provider asked to wait has passed.
    @ObservationIgnored private let now: () -> Date

    /// `preferredLanguages` are the languages the person prefers, first first, as the system lists them.
    init(services: @escaping @MainActor () -> Services?,
         preferredLanguages: @escaping () -> [String] = { Locale.preferredLanguages },
         now: @escaping () -> Date = { Date() }) {
        self.services = services
        self.now = now
        languages = TranslationLanguageState(preferred: preferredLanguages)
    }

    /// How long is left before `ref`'s request for `operation` may be sent again, as Try Again asks for it, where the
    /// provider it goes to turned it away for too many requests and said how long to wait; nil where it may be sent
    /// now, as to another engine. Asked for meanwhile, the column shows why and how long is left, and sends nothing. A
    /// translation is of the item the column shows, as an image or not.
    func tooSoonToTryAgain(_ operation: DerivedTextOperation, for ref: ContentRef) -> Duration? {
        guard let services = services() else { return nil }
        return waitHolding(operation, for: ref, isImage: operation == .extractText || isImage, services)?
            .waitLeft(at: now())
    }

    /// How long is left before `ref`'s request for `operation` may go where `choice` sends it, as a With menu chose it,
    /// where that provider turned it away for too many requests; nil for another engine.
    func tooSoon(_ operation: DerivedTextOperation, for ref: ContentRef, choosing choice: EngineChoice,
                 isImage: Bool) -> Duration? {
        guard let services = services() else { return nil }
        return waitHolding(operation, for: ref, isImage: isImage, choosing: choice, services)?.waitLeft(at: now())
    }

    /// How long is left before translating `ref` into `language`, or with none into the language Try Again asks for,
    /// may be asked for, where the provider it goes to turned that translation away for too many requests. Another
    /// language, or another engine, is a new request, which goes.
    func tooSoonToTranslate(_ ref: ContentRef, isImage: Bool, into language: Locale.Language?) -> Duration? {
        guard let services = services() else { return nil }
        return waitHolding(.translate, for: ref, isImage: isImage, into: language, services)?.waitLeft(at: now())
    }

    /// The wait that holds `ref`'s request for `operation`, made with `choice`, else with the engine its item's requests
    /// go to now, and for a translation into `language`, else the one Try Again asks for; nil where it may be sent
    /// now. An image translated with a cloud model is read first, where its text isn't known, by the engine that reads
    /// its text, unless the model reads it and translates in one request; with this Mac's, here.
    private func waitHolding(_ operation: DerivedTextOperation, for ref: ContentRef, isImage: Bool,
                             into language: Locale.Language? = nil, choosing choice: EngineChoice? = nil,
                             _ services: Services) -> GenerationError? {
        let derivedText = services.derivedText
        let isImageTranslation = operation == .translate && isImage
        // Most items have no wait: their engines needn't be made.
        guard derivedText.hasWaits(for: ref, operation: operation)
                || isImageTranslation && derivedText.hasWaits(for: ref, operation: .extractText) else { return nil }
        // A With menu's choice names its provider, whether or not its engine can be made.
        let engine: (any ChosenEngine)?
        let providers: Set<ProviderPreset.ID>
        switch choice {
        case .cloud(let provider)?:
            engine = if case .success(let made)? = services.providerEngine?(operation, provider) { made } else { nil }
            providers = [provider]
        case .onThisMac?:
            (engine, providers) = (nil, [])
        case nil:
            engine = chosenEngine(for: operation, of: ref, services)
            providers = DerivedTextCoordinator.providers(of: engine)
        }
        guard operation == .translate else {
            return derivedText.waitingFailure(for: ref, operation: operation, sendingTo: providers)
        }
        let target = requestedTarget(language, for: ref, derivedText)
        guard isImageTranslation else {
            return derivedText.waitingFailure(for: ref, operation: .translate, sendingTo: providers, into: target)
        }
        let readsHere = (choice ?? self.choice(for: .translate, of: ref)) == .onThisMac
        return derivedText.waitingFailure(
            translatingImage: ref, into: target,
            recognizingWith: readsHere ? nil : chosenEngine(for: .extractText, of: ref, services),
            translatingWith: engine, sendingTo: providers)
    }

    /// The language translating `ref` asks for: `language`; else, as Try Again asks for it, after a translation into
    /// the language its text is in already, the next one, else the language that failed or the one shown, else the
    /// one translations are made in; in the region the person wants it in. A column not open for `ref` shows, once it
    /// opens, the request under way, else the latest one's ending.
    private func requestedTarget(_ language: Locale.Language?, for ref: ContentRef,
                                 _ derivedText: DerivedTextCoordinator) -> Locale.Language {
        let isShown = self.ref == ref && showing == .translation
        let column = isShown ? translationContents?.column : nil
        let asked = isShown ? column?.askedLanguage
            : derivedText.runningRequest(for: ref, operation: .translate)?.targetLanguage
                ?? derivedText.failedRequest(for: ref, operation: .translate)?.targetLanguage
                ?? derivedText.shownRequest(for: ref, operation: .translate)?.targetLanguage
        var target = language ?? asked.map(Locale.Language.init(identifier:)) ?? translationTarget
        if language == nil, case .failed(let error, _)? = column, error.kind == .alreadyInTargetLanguage,
           let next = languages.target(after: target) {
            target = next
        }
        return languages.variant(of: target)
    }

    /// Says that a request a person asks for waits, `left` being how long is left of the wait its provider asked for
    /// after too many requests: a beep, and VoiceOver hears how long is left. The library sends nothing, and the column
    /// shows why.
    private func warn(_ left: Duration?, _ services: Services) {
        guard let left else { return }
        NSSound.beep()
        services.announce(RetryCountdown.spoken(left))
    }

    /// What the text column shows; nil while another column, or none, shows, or without the library.
    var textColumn: TextColumn? {
        guard let column = textContents?.column, let ref, let services = services() else { return textContents?.column }
        return column.waiting { waitHolding(.extractText, for: ref, isImage: true, services)?.notBefore }
    }

    /// What the translation column shows; nil while another column, or none, shows, or without the library.
    var translationColumn: TranslationColumn? {
        guard let column = translationContents?.column, let ref, let services = services() else {
            return translationContents?.column
        }
        return column.waiting { waitHolding(.translate, for: ref, isImage: isImage, services)?.notBefore }
    }

    private var textContents: ResultColumnContents.Contents<TextColumn>? {
        guard showing == .text, let ref, let derivedText = services()?.derivedText else { return nil }
        return ResultColumnContents.text(for: ref, in: derivedText, kept: kept)
    }

    private var translationContents: ResultColumnContents.Contents<TranslationColumn>? {
        guard showing == .translation, let ref, let derivedText = services()?.derivedText else { return nil }
        return ResultColumnContents.translation(for: ref, isImage: isImage, in: derivedText, kept: kept)
    }

    /// Where the column's result is made, or was: what made what the store kept, where that is what it shows; else
    /// what makes, or made, what it shows, as the library knows it; while the text in an image is read first, where it
    /// is read. With nothing made, where the next request goes: the engine chosen for the item, or Settings'.
    var engine: ColumnEngine {
        guard let ref, let operation, let services = services() else { return .onThisMac }
        let translation = translationContents
        if translation?.column.isRecognizingText == true {
            return ColumnEngine(named: services.derivedText.engineName(for: ref, operation: .extractText))
        }
        if let keptBy = textContents?.keptBy ?? translation?.keptBy { return ColumnEngine(named: keptBy) }
        if let name = services.derivedText.engineName(for: ref, operation: operation) {
            return ColumnEngine(named: name)
        }
        switch engine(for: operation, of: ref, services) {
        case .success(let engine?)?: return .cloud((engine as? any SendingEngine)?.model.displayName)
        case .failure?: return .cloud(nil)
        case .success(nil)?, nil: return .onThisMac
        }
    }

    /// What the result the column shows took, as its model counted it, and about what that cost: nil while it shows
    /// no saved result, or one whose engine counted nothing, as this Mac's.
    var usage: String? { UsageWords.describe(textContents?.result ?? translationContents?.result) }

    /// What VoiceOver calls the column by: where its result is made, or was, or is to be. While the text in an image is
    /// read first, the engine that is to translate it, where the subtitle names the one reading it.
    var titleEngine: ColumnEngine {
        guard translationColumn?.isRecognizingText == true, let ref,
              let name = services()?.derivedText.translatorName(waitingFor: ref) else { return engine }
        return ColumnEngine(named: name)
    }

    /// The question the column asks before a request goes to a cloud model, as the Item menu answers it: where it
    /// would go, what it would send, and its "Don't ask again", where it offers one; nil while it asks nothing.
    var menuQuestion: ActionMenu.Question? {
        let asked: SendQuestion? = switch (textColumn, translationColumn) {
        case (.asking(let question)?, _), (_, .asking(let question)?): question
        default: nil
        }
        guard let asked else { return nil }
        return ActionMenu.Question(provider: asked.provider, content: asked.content, sendIsDefault: asked.sendIsDefault,
                                   offersDontAskAgain: asked.dontAskAgain != nil, keepsAnswer: keepsAnswer)
    }

    /// The whole result the column shows, made now or kept from before: what Copy and Save as Snippet take.
    var text: String? { textColumn?.wholeText ?? translationColumn?.wholeText }

    /// The operation the column shows the result of.
    private var operation: DerivedTextOperation? {
        showing.map { $0 == .text ? .extractText : .translate }
    }

    /// The latest job's ending that the column shows, which tells one ending from another; nil while it shows
    /// something else.
    var ending: UUID? {
        guard let ref, let operation, let derivedText = services()?.derivedText else { return nil }
        return derivedText.latestEnding(for: ref, operation: operation)
    }

    /// Whether the column shows how the latest job just ended, rather than a result kept from before.
    var isJustMade: Bool { ending != nil }

    /// Whether a recognition or a translation is under way or waiting its turn: the column offers to stop it.
    var isRunning: Bool { textColumn?.isRecognizing == true || translationColumn?.isTranslating == true }

    /// Whether there is a job to stop: one under way or waiting its turn, or one asked for that waits on what the
    /// store kept.
    var canStop: Bool {
        guard let ref, let operation, let derivedText = services()?.derivedText else { return false }
        return isRunning || derivedText.isWaitingToStart(ref, operation: operation)
    }

    /// The language translations are made in: the one fixed in Settings, else the last used one, else the first the
    /// person prefers.
    var translationTarget: Locale.Language {
        let targets: (fixed: String?, lastUsed: String?) = services()?.translationTargets() ?? (nil, nil)
        return languages.target(fixed: targets.fixed, lastUsed: targets.lastUsed)
    }

    /// The language menu for the item shown: the language its translation is in, or else the one translations are
    /// made in, chosen.
    var languageMenu: TranslationLanguageMenu {
        let shown = translationColumn?.language.map(Locale.Language.init(identifier:))
        return languages.menu(for: ref, chosen: shown ?? translationTarget)
    }

    // MARK: The text in an image

    /// Opens the text column for the image `ref` and recognizes its text unless something was made of it already, as
    /// quick access does. Asked for while the column says a recognition failed, or found no text, it tries again.
    func showText(_ ref: ContentRef) {
        guard let services = services() else { return }
        if self.ref == ref, showing == .text, textColumn?.offersTryAgain == true {
            warn(tooSoonToTryAgain(.extractText, for: ref), services)
            extractText()
            return
        }
        if self.ref != ref || showing != .text {
            open(ref, .text, isImage: true, itemText: nil, services)
        }
        services.derivedText.extractTextUnlessMade(from: ref, keepingLineBreaks: services.keepsLineBreaks(),
                                                   using: chosenEngine(for: .extractText, of: ref, services))
    }

    // MARK: Asking before sending

    /// Whether sending the question the column shows keeps the answer, as its "Don't ask again" says.
    var keepsAnswer: Bool {
        guard let ref, let operation, let derivedText = services()?.derivedText else { return false }
        return derivedText.keepsAnswer(for: ref, operation: operation)
    }

    /// Turns "Don't ask again" on or off for the question the column shows.
    func setKeepsAnswer(_ keeps: Bool) {
        guard let ref, let operation else { return }
        services()?.derivedText.setKeepsAnswer(keeps, for: ref, operation: operation)
    }

    /// Answers the question the column shows before a request goes to a cloud model, as quick access asked it: sends
    /// the request, keeping the answer as "Don't ask again" says, or cancels it.
    func answerQuestion(send: Bool) {
        guard let ref, let operation, let derivedText = services()?.derivedText else { return }
        derivedText.answer(for: ref, operation: operation, send: send)
    }

    /// Opens Settings › AI, where a key is added again or another model chosen: what a failed request to a cloud
    /// model offers.
    func openAISettings() {
        services()?.openAISettings()
    }

    /// Settings cleared every saved result: the column reads again what the store keeps of the item it shows.
    func savedResultsCleared() {
        guard let ref, let operation, let derivedText = services()?.derivedText else { return }
        reading?.cancel()
        let opening = opening
        reading = Task { [weak self] in
            let saved = await derivedText.savedResult(for: ref, operation: operation)
            guard !Task.isCancelled, let self, self.opening == opening else { return }
            kept = KeptResult(source: ref, result: saved)
        }
    }

    /// Opens the page of the provider's account that sets right a request it turned away, in a browser.
    func openAccountPage(_ page: AccountPage) {
        services()?.openAccountPage(page.url)
    }

    /// The system's request to download the languages a translation on this Mac needs, while it asks: the column runs
    /// it, so the system asks in a sheet over the Library window.
    private(set) var languageDownload: LanguageDownload?
    /// The item whose translation asked for `languageDownload`.
    @ObservationIgnored private var languageDownloadRef: ContentRef?
    /// Reads what the pair needs once the person has answered, and translates again where it is downloaded.
    @ObservationIgnored private(set) var checkingDownloadedPair: Task<Void, Never>?

    /// Asks the system to download `pair`'s languages, as the translation column's Download… does. A request still
    /// under way gives way to it.
    func downloadLanguages(_ pair: TranslationPair) {
        guard showing == .translation, let ref, let services = services() else { return }
        languageDownloadRef = ref
        languageDownload = services.derivedText.languageDownload(pair, after: languageDownload)
    }

    /// The person answered the system about `download`'s languages: the language menu's marks are read again, and
    /// where the pair is downloaded now and the column still says the same item's translation needs it, the item is
    /// translated again, as Try Again does, which is what the languages were downloaded for. The system says nothing of
    /// whether they were, and languages still downloading in the background aren't downloaded yet: Try Again
    /// translates once they are.
    func languageDownloadEnded(_ download: LanguageDownload) {
        guard download === languageDownload else { return }
        languageDownload = nil
        let asker = languageDownloadRef
        languageDownloadRef = nil
        guard let derivedText = services()?.derivedText else { return }
        languages.showAgain(in: derivedText)
        readLanguageMarks()
        checkingDownloadedPair?.cancel()
        checkingDownloadedPair = Task { [weak self] in
            let status = await derivedText.status(of: download.pair)
            guard !Task.isCancelled, let self, status == .installed, let asker, asker == ref,
                  translationColumn?.languagesToDownload == download.pair else { return }
            translateAgain(into: nil)
        }
    }

    /// Makes what the column shows again on this Mac, as it was asked for: what a person asks for where a cloud model
    /// couldn't make it. The item's requests of the kind are made here while the detail shows it, as With makes them;
    /// Settings still chooses where other items' go.
    func useOnThisMac() {
        chooseEngine(.onThisMac)
    }

    /// Whether the column's subtitle is the menu of engines for the item it shows: there is more than this Mac's to
    /// choose for what it shows. Asked each time the column draws, so by the cheap check where the app gives one; only
    /// without it are the engines listed and counted.
    var choosesEngine: Bool {
        guard let operation, let services = services() else { return false }
        if let offers = services.offersEngineChoice { return offers(operation) }
        return (services.engineChoices?(operation).count ?? 0) > 1
    }

    /// What the subtitle's menu offers for the item the column shows: the engines a person may choose, the one its
    /// requests go to checked. Nil where there is nothing but this Mac's to choose, or nothing shown.
    func engineMenu() -> ActionMenu.Engines? {
        guard let operation, let engines = engines(for: operation, of: ref, isImage: isImage, hasKeptText: false),
              engines.offersChoice else { return nil }
        return engines
    }

    /// The subtitle's menu as it opens: what it offers, its title, and what choosing makes. A choice is for the item
    /// and the result the column showed as the menu opened: once the column shows another item, or the other result, it
    /// makes nothing, so that one item's engine never sends another's content.
    func engineChooser() -> (engines: ActionMenu.Engines, title: String, choose: (EngineChoice) -> Void)? {
        guard let engines = engineMenu(), let item = ref?.itemID, let shown = showing else { return nil }
        return (engines, shown == .text ? "Extract Text With" : "Translate With", { [weak self] choice in
            guard let self, ref?.itemID == item, showing == shown else { return }
            chooseEngine(choice)
        })
    }

    /// Makes what the column shows again with `choice`, as its subtitle's menu, or Use on This Mac, chose it: the
    /// item's requests of the kind go there while the detail shows it.
    func chooseEngine(_ choice: EngineChoice) {
        guard let ref else { return }
        switch showing {
        case .text?: extractText(with: choice, for: ref)
        case .translation?: translate(with: choice, for: ref, isImage: isImage, itemText: itemText)
        case nil: break
        }
    }

    /// Recognizes the text in the image `ref` with `choice`, as Extract Text With chose it: in the column, opened
    /// where it isn't, again where it was made before. The image's text is made there while the detail shows it, as
    /// Try Again makes it.
    func extractText(with choice: EngineChoice, for ref: ContentRef) {
        guard let services = services() else { return }
        // With the provider that turned the request away, it waits: the library sends nothing, and the column shows
        // why. Another engine goes.
        let left = tooSoon(.extractText, for: ref, choosing: choice, isImage: true)
        choose(choice, for: .extractText, of: ref)
        if self.ref != ref || showing != .text {
            // A column that opens on the wait says how long is left with its name, once, after a beep.
            open(ref, .text, isImage: true, itemText: nil, services, refused: left)
            if left != nil { NSSound.beep() }
        } else {
            warn(left, services)
        }
        extractText()
    }

    /// Translates `ref` with `choice`, as Translate With chose it: in the column, opened where it isn't, again where it
    /// was translated before, into the language Try Again would translate it into: that of the latest request, else
    /// the one Translate would translate it into. The item is translated there while the detail shows it, as Try Again
    /// and another language translate it.
    func translate(with choice: EngineChoice, for ref: ContentRef, isImage: Bool, itemText: String?) {
        guard let services = services() else { return }
        let left = tooSoon(.translate, for: ref, choosing: choice, isImage: isImage)
        // Told before the column opens, as `tooSoon` tells it, whatever the column reads meanwhile.
        let target = requestedTarget(nil, for: ref, services.derivedText)
        choose(choice, for: .translate, of: ref)
        if self.ref != ref || showing != .translation {
            open(ref, .translation, isImage: isImage, itemText: itemText, services, refused: left)
            readLanguageMarks()
            if left != nil { NSSound.beep() }
        } else {
            warn(left, services)
        }
        translate(into: target)
    }

    /// Recognizes the column's image again, as its own Try Again and Extract Text buttons ask for it. A request that
    /// waits beeps and says how long is left; the library sends nothing, and the column shows why.
    func extractTextAgain() {
        guard showing == .text, let ref, let services = services() else { return }
        warn(tooSoonToTryAgain(.extractText, for: ref), services)
        extractText()
    }

    /// Translates the item shown again, into `language` or as Try Again asks for it, as the column's own buttons ask
    /// for it. A request that waits beeps and says how long is left; the library sends nothing, and the column shows
    /// why.
    func translateAgain(into language: Locale.Language?) {
        guard showing == .translation, let ref, let services = services() else { return }
        warn(tooSoonToTranslate(ref, isImage: isImage, into: language), services)
        translate(into: language)
    }

    /// Recognizes the column's image again, as Try Again does: with the engine chosen for the item, or else the one
    /// Settings chose for the task.
    func extractText() {
        guard showing == .text, let ref, let services = services() else { return }
        services.derivedText.extractText(from: ref, keepingLineBreaks: services.keepsLineBreaks(),
                                         using: chosenEngine(for: .extractText, of: ref, services))
    }

    // MARK: Engines

    /// The engine a person chose for `ref`'s requests for `operation`, where they chose one for its item.
    private func choice(for operation: DerivedTextOperation, of ref: ContentRef) -> EngineChoice? {
        guard let chosen = chosenEngines, chosen.item == ref.itemID else { return nil }
        return chosen.choices[operation]
    }

    /// Keeps `choice` for `ref`'s item's requests for `operation`, beside what was chosen for its other requests.
    private func choose(_ choice: EngineChoice, for operation: DerivedTextOperation, of ref: ContentRef) {
        var choices = chosenEngines?.item == ref.itemID ? chosenEngines?.choices ?? [:] : [:]
        choices[operation] = choice
        chosenEngines = (ref.itemID, choices)
    }

    /// The engine `ref`'s requests for `operation` go to: the one a person chose for its item, else the one Settings
    /// chose for the task; nil for this Mac's. Or why they can't go; nil where nothing says, as this Mac's.
    private func engine(for operation: DerivedTextOperation, of ref: ContentRef,
                        _ services: Services) -> Result<(any ChosenEngine)?, GenerationError>? {
        switch choice(for: operation, of: ref) {
        case .onThisMac?: .success(nil)
        case .cloud(let provider)?: services.providerEngine?(operation, provider).map { $0 }
        case nil: services.requestEngine?(operation)
        }
    }

    /// The engine a request for `ref`'s `operation` goes to, made as it is asked for: nil for this Mac's, or one that
    /// says why the request can't go.
    private func chosenEngine(for operation: DerivedTextOperation, of ref: ContentRef,
                              _ services: Services) -> (any ChosenEngine)? {
        switch engine(for: operation, of: ref, services) {
        case .success(let engine)?: engine
        case .failure(let reason)?: RefusedEngine(reason: reason)
        case nil: nil
        }
    }

    /// The engine that reads the text in the image `ref` for its translation, where it isn't known: this Mac's where
    /// this Mac was chosen to translate it, else the one its text is made with.
    private func readingEngine(of ref: ContentRef, _ services: Services) -> (any ChosenEngine)? {
        choice(for: .translate, of: ref) == .onThisMac ? nil : chosenEngine(for: .extractText, of: ref, services)
    }

    /// What a With menu offers for `entry`'s requests for `operation`, as `engines(for:of:isImage:hasKeptText:)` says,
    /// for an image whose text `marks` know to be kept reading nothing first.
    func engines(for operation: DerivedTextOperation, of entry: LibraryEntry?,
                 marks: LibraryResultMarks) -> ActionMenu.Engines? {
        engines(for: operation, of: entry?.ref, isImage: entry?.kind == .image,
                hasKeptText: entry.map { marks.hasKeptText($0.ref) } == true)
    }

    /// What a With menu offers for `ref`'s requests for `operation`: the engines a person may choose, a With menu only
    /// where there is more than this Mac's; the one they go to checked, the one chosen for the item or else Settings';
    /// and where the item that makes a request sends it, which it says even where only this Mac is offered now, as for
    /// a provider chosen for the item whose key went since. For no item, it is what Settings chose. `isImage` and
    /// `hasKeptText` say whether translating it reads an image whose text isn't known yet. Nil without the library's
    /// services.
    func engines(for operation: DerivedTextOperation, of ref: ContentRef?, isImage: Bool,
                 hasKeptText: Bool) -> ActionMenu.Engines? {
        guard let services = services() else { return nil }
        func offered(_ operation: DerivedTextOperation) -> (options: [RequestEngineOption], current: EngineChoice?,
                                                            option: RequestEngineOption?) {
            let options = services.engineChoices?(operation) ?? []
            let current = ref.flatMap { choice(for: operation, of: $0) } ?? options.first(where: \.isDefault)?.choice
            let option = RequestEngineOption.offered(current, among: options) {
                if case .failure(let error)? = services.providerEngine?(operation, $0) { error.message } else { nil }
            }
            return (options, current, option)
        }
        let made = offered(operation)
        let readsImage = operation == .translate && isImage && !hasKeptText
            && ref.map { services.derivedText.needsReading($0) } == true
        let destination = RequestDestination(operation, maker: made.option,
                                             reader: readsImage ? offered(.extractText).option : nil,
                                             translatesHere: ref.flatMap { choice(for: .translate, of: $0) } == .onThisMac)
        return ActionMenu.Engines(options: made.options, current: made.current, destination: destination)
    }

    // MARK: Translation

    /// Opens the translation column for `ref` and translates it into the language translations are made in, unless
    /// something was made of it already; an image's text is recognized first where none is known. Asked for while the
    /// column says a translation failed, it tries again. `itemText` is the item's own text, where the detail has it,
    /// for telling its language.
    func showTranslation(_ ref: ContentRef, isImage: Bool, itemText: String?) {
        guard let services = services() else { return }
        if self.ref == ref, showing == .translation, translationColumn?.offersTryAgain == true {
            warn(tooSoonToTranslate(ref, isImage: isImage, into: nil), services)
            translate()
            return
        }
        if self.ref != ref || showing != .translation {
            open(ref, .translation, isImage: isImage, itemText: itemText, services)
        }
        readLanguageMarks()
        let target = translationTarget
        let translator = chosenEngine(for: .translate, of: ref, services)
        if isImage {
            services.derivedText.translateImageUnlessMade(ref, to: target,
                                                          keepingLineBreaks: services.keepsLineBreaks(),
                                                          recognizingWith: readingEngine(of: ref, services),
                                                          translatingWith: translator)
        } else {
            services.derivedText.translateUnlessMade(ref, to: target, using: translator)
        }
    }

    /// Translates the item shown again: into `language` when given; else, where its text is in the language asked
    /// for already, into the one the column offers next; else into the language that failed or the one shown, or the
    /// one translations are made in.
    func translate(into language: Locale.Language? = nil) {
        guard showing == .translation, let ref, let services = services() else { return }
        // What saving the translation before came to isn't this one's.
        saveMessage = nil
        // A language the column names is kept without its region: it is made in the region the person wants it in.
        let target = requestedTarget(language, for: ref, services.derivedText)
        // The text in an image is translated again as it was recognized, and recognized first only where it never was.
        let translator = chosenEngine(for: .translate, of: ref, services)
        if isImage {
            services.derivedText.translateText(inImage: ref, to: target, keepingLineBreaks: services.keepsLineBreaks(),
                                               recognizingWith: readingEngine(of: ref, services),
                                               translatingWith: translator)
        } else {
            services.derivedText.translate(ref, to: target, using: translator)
        }
    }

    /// Chooses a language from a language menu, by its code, for `ref`: kept as the last used one, for quick access
    /// too, and the item's translation shows in it, made in it unless the column shows a whole one in it or one is
    /// being made in it. A code that names no language chooses nothing.
    func chooseLanguage(_ code: String, for ref: ContentRef, isImage: Bool, itemText: String?) {
        guard let code = TranslationTargets.code(of: code), let services = services() else { return }
        services.keepLastUsed(code)
        let language = languages.variant(of: Locale.Language(identifier: code))
        let opens = self.ref != ref || showing != .translation
        // A column that opens says so once it knows whether the language chosen waits (`translateUnlessShown`).
        if opens { open(ref, .translation, isImage: isImage, itemText: itemText, services, announces: false) }
        readLanguageMarks()
        // A whole translation kept in that language shows as it is: until the store has said, it waits for it.
        let opening = opening
        let reading = reading
        Task { [weak self] in
            await reading?.value
            guard let self, self.opening == opening else { return }
            translateUnlessShown(in: language, opened: opens)
        }
    }

    /// Translates the item shown into `language`, unless the column shows a whole translation in it or one is being
    /// made in it. One made in the background in that language becomes the person's, made again as theirs.
    private func translateUnlessShown(in language: Locale.Language, opened: Bool) {
        guard let ref, let services = services() else { return }
        let derivedText = services.derivedText
        let isBackground = derivedText.job(for: ref, operation: .translate).map { $0.priority < .user } ?? false
        if !isBackground, let column = translationColumn, column.isTranslating || column.wholeText != nil,
           column.language.map(Locale.Language.init(identifier:))?.isSameLanguage(as: language) == true {
            if opened { announceOpened(.translation, saying: tryAgainWait(.translation, of: ref), services) }
            return
        }
        // The language the provider turned away for too many requests isn't sent to it again before the time it said:
        // the library sends nothing, and the column shows why. A column that opened on the wait says how long is left
        // with its name, after a beep; one about to be sent says no wait.
        let left = tooSoonToTranslate(ref, isImage: isImage, into: language)
        if opened {
            announceOpened(.translation, saying: left, services)
            if left != nil { NSSound.beep() }
        } else {
            warn(left, services)
        }
        translate(into: language)
    }

    /// Chooses a language from the column's own language menu, for the item it shows.
    func chooseLanguage(_ code: String) {
        guard let ref else { return }
        chooseLanguage(code, for: ref, isImage: isImage, itemText: itemText)
    }

    /// Tells the language of the item shown, from its own text or, for an image, from the text recognized in it in
    /// this session, and reads what translating it into each language needs, for the language menu.
    func readLanguageMarks() {
        guard showing == .translation, let ref, let derivedText = services()?.derivedText else { return }
        let itemText = itemText
        let isImage = isImage
        languages.readMarks(for: ref, text: { isImage ? derivedText.recognizedText(in: ref) : itemText },
                            in: derivedText)
    }

    // MARK: Either column

    /// Opens the column for `ref`, reading what was kept of the result it shows, and says so unless `announces` is
    /// false: opened on a request that waits, `refused`, with how long is left.
    private func open(_ ref: ContentRef, _ column: ResultColumn, isImage: Bool, itemText: String?,
                      _ services: Services, announces: Bool = true, refused: Duration? = nil) {
        close()
        self.ref = ref
        showing = column
        self.isImage = isImage
        self.itemText = itemText
        let opening = opening
        let operation: DerivedTextOperation = column == .text ? .extractText : .translate
        let derivedText = services.derivedText
        reading = Task { [weak self] in
            let saved = await derivedText.savedResult(for: ref, operation: operation)
            guard !Task.isCancelled, let self, self.opening == opening else { return }
            kept = KeptResult(source: ref, result: saved)
            // Said once what it shows is read, named for what made it; opened on a request that waits, with how long
            // is left, once: the wait that held the request it opened on, else that of the Try Again it offers.
            guard announces else { return }
            announceOpened(column, saying: refused ?? tryAgainWait(column, of: ref), services)
        }
    }

    /// Says the column opened, named for what made what it shows, and how long is left of a wait, `left`.
    private func announceOpened(_ column: ResultColumn, saying left: Duration?, _ services: Services) {
        let title = column == .text ? TextColumnWords.spokenTitle(engine: engine)
            : TranslationColumnWords.spokenTitle(engine: titleEngine)
        services.announce(left.map { "\(title). \(RetryCountdown.spoken($0))" } ?? title)
    }

    /// How long is left of the wait holding the Try Again the column offers beside a failure, while nothing is under
    /// way or about to start for it: what the column says as it opens.
    private func tryAgainWait(_ column: ResultColumn, of ref: ContentRef) -> Duration? {
        let offersTryAgain = column == .text ? textColumn?.offersTryAgain : translationColumn?.offersTryAgain
        guard offersTryAgain == true, !canStop else { return nil }
        return column == .text ? tooSoonToTryAgain(.extractText, for: ref)
            : tooSoonToTranslate(ref, isImage: isImage, into: nil)
    }

    func stop() {
        guard let ref, let operation else { return }
        services()?.derivedText.stop(ref, operation: operation)
    }

    /// Closes the column. A job under way goes on, and a save under way ends saying nothing.
    func close() {
        reading?.cancel()
        reading = nil
        checkingDownloadedPair?.cancel()
        checkingDownloadedPair = nil
        opening = UUID()
        ref = nil
        showing = nil
        isImage = false
        itemText = nil
        kept = nil
        copiedNote?.cancel()
        copiedNote = nil
        isCopied = false
        saveMessage = nil
        savedTexts = []
        hoveredLine = nil
        endings.reset()
    }

    /// The detail now shows `ref`, or nothing: the column closes unless it is that item's. The same item saved again,
    /// as after an edit, is another version: the column stays and shows what was made of that version, offering to
    /// make it where nothing was. `itemText` is the item's own text, where the detail has it.
    func follow(_ ref: ContentRef?, itemText: String? = nil) {
        // What a person chose for an item holds while the detail shows it.
        if chosenEngines?.item != ref?.itemID { chosenEngines = nil }
        guard let current = self.ref, current != ref else { return }
        guard let ref, ref.itemID == current.itemID, let column = showing, let services = services() else {
            close()
            return
        }
        open(ref, column, isImage: isImage, itemText: itemText ?? self.itemText, services, announces: false)
    }

    /// Copies the column's whole result, or `part` of it as its own Copy hands it over, and says so. Returns whether
    /// the clipboard was written.
    @discardableResult
    func copy(_ part: String? = nil) -> Bool {
        guard ref != nil, let text = part ?? text, let services = services(), services.copyText(text) else {
            return false
        }
        isCopied = true
        services.announce("Copied")
        copiedNote?.cancel()
        copiedNote = Task { [weak self] in
            try? await Task.sleep(for: Self.copiedNoteDuration)
            guard !Task.isCancelled else { return }
            self?.isCopied = false
        }
        return true
    }

    /// What the column calls its result: "Text" or "Translation".
    var resultName: String { showing == .translation ? "Translation" : "Text" }

    /// Saves the column's whole result as a snippet of its own, and returns what that came to, as the column says it;
    /// nil where there was no whole result to save, a save was under way already, or the column closed meanwhile.
    @discardableResult
    func saveAsSnippet() async -> String? {
        let opening = opening
        let name = resultName
        guard ref != nil, savingOpening != opening, let text, let services = services() else { return nil }
        guard !savedTexts.contains(text) else { return say("Already in Snippets", services) }
        savingOpening = opening
        defer { if savingOpening == opening { savingOpening = nil } }
        do {
            try await services.saveSnippet(text)
            guard self.opening == opening else { return nil }
            savedTexts.insert(text)
            return say("\(name) saved to Snippets", services)
        } catch {
            guard self.opening == opening else { return nil }
            return say("The \(name.lowercased()) couldn't be saved. Try again.", services)
        }
    }

    private func say(_ message: String, _ services: Services) -> String {
        saveMessage = message
        services.announce(message)
        return message
    }

    /// What VoiceOver hears as a job ends here without a new result, once per ending; nil otherwise. What the column
    /// shows as it opens is only shown.
    func endingToAnnounce() -> String? {
        let words: String?
        let isRead: Bool
        if let column = textColumn {
            (words, isRead) = (column.endingWords, column.isRead)
        } else if let column = translationColumn {
            (words, isRead) = (column.endingWords, column.isRead)
        } else {
            return endings.words(for: nil, isOpen: true)
        }
        guard let ref else { return nil }
        return endings.words(for: (ref: ref, ending: ending, words: words, isRead: isRead), isOpen: true)
    }

    /// Says how a job just ended without a new result, where it did.
    func announceEnding() {
        guard let words = endingToAnnounce() else { return }
        services()?.announce(words)
    }
}

/// Where the Library's result column goes beside the item.
enum LibraryResultLayout {
    /// Narrower than this, the detail shows the column under the item.
    static let sideBySideWidth: CGFloat = 640

    static func isSideBySide(width: CGFloat) -> Bool { width >= sideBySideWidth }
}

/// What keys pressed in the Library's result text do before the text takes them: Escape closes the column, and ⌘.
/// stops a recognition or a translation, and never closes the column, so that one pressed just as the job ends isn't
/// taken as Escape. Held down, either has acted already.
@MainActor
enum LibraryResultKeys {
    /// True when the column took the key.
    static func handle(_ event: NSEvent, _ column: LibraryResultColumn) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isEscape = Int(event.keyCode) == kVK_Escape && modifiers.subtracting(.shift).isEmpty
        // ⇧⌘. too, where the keyboard needs Shift for the full stop.
        let isCommandPeriod = event.charactersIgnoringModifiers == "." && modifiers.subtracting(.shift) == .command
        guard isEscape || isCommandPeriod else { return false }
        guard !event.isARepeat else { return true }
        if isEscape { column.close() } else { column.stop() }
        return true
    }
}
