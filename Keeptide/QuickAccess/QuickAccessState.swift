import CoreGraphics
import Foundation
import Observation

/// Where quick access gets its search pages: the search service, or a stand-in in tests.
protocol QuickAccessSearch: Sendable {
    func search(_ request: SearchRequest) -> AsyncThrowingStream<SearchPage, Error>
}

extension SearchService: QuickAccessSearch {}

/// Where quick access reads how clips were used: the local usage store, or a stand-in in tests.
protocol QuickAccessUsage: Sendable {
    func frequent(minimumCount: Int64, since: Date, limit: Int) async throws -> [UsageSummary]
    func recentlyUsed(limit: Int) async throws -> [UsageSummary]
}

extension LocalUsageStore: QuickAccessUsage {}

/// Where quick access moves a clip or snippet to Recently Deleted and back: the library's maintenance, which keeps one
/// library's lifetime and takes one action at a time, or a stand-in in tests.
@MainActor
protocol QuickAccessLifecycle: AnyObject, Sendable {
    /// Moves exactly this facet generation to Recently Deleted; nil when it could not.
    func moveToRecentlyDeleted(_ ref: ContentRef) async -> DeletedFacetIdentity?
    /// Puts back what a move took; false when it could not.
    func recover(_ target: DeletedFacetIdentity) async -> Bool
}

/// What one Move to Recently Deleted from quick access took off the strip, for its undo.
struct QuickAccessDeletion: Sendable {
    /// What went to Recently Deleted.
    let moved: DeletedFacetIdentity
    let ref: ContentRef
    let title: String
    let rows: SelectionCoordinator.RemovedRows
    /// The library it was moved in, held so that it is told apart from any library opened since: an undo puts back
    /// only what this one moved.
    let lifecycle: any QuickAccessLifecycle
}

/// The store-backed services quick access reads and acts through; nil while the
/// library is not open.
@MainActor
struct QuickAccessServices {
    let repository: ContentRepository
    let search: (any QuickAccessSearch)?
    let paste: PasteService
    /// The active library's in-memory paste queue. Closing this panel does not end it.
    var pasteQueue: PasteQueueSession? = nil
    /// What the strip frames and the image preview show comes from here; without it they show only what a
    /// row already knows.
    var preview: PreviewService? = nil
    /// How clips were used: the frequent wing, and the clips used last, which it places among the recent clips.
    /// Without it there is no wing, and the recent clips go by their copies alone.
    var usage: (any QuickAccessUsage)? = nil
    /// Saving a capture as a snippet uses the same service and transaction rules as the library.
    var library: LibraryService? = nil
    /// Local-only file authorization. These never leave the active store generation.
    var fileAccess: FileAccessStore? = nil
    var fileAccessIdentity: StoreIdentity? = nil
    /// The collections the memo lists can narrow to; without it there are none.
    var collections: (any QuickAccessCollections)? = nil
    /// Moving snippets between collections and marking them as favorites; without it a saved clip can only be saved.
    var collectionChanges: (any QuickAccessCollectionChanges)? = nil
    /// Moving clips and snippets to Recently Deleted and back; without it nothing can be moved there from the panel.
    var lifecycle: (any QuickAccessLifecycle)? = nil
    /// Recognizing the text in images and reading what was recognized before; without it the preview has no text
    /// column.
    var derivedText: DerivedTextCoordinator? = nil
    /// Loading the previews of links' pages; without it link cards show their links alone.
    var linkPreviews: LinkPreviewCenter? = nil
    /// Catches a pending usage mirror up before an activity-ordered browse reads it.
    var synchronizeSearch: (@MainActor @Sendable () async throws -> Void)? = nil
    /// The engine a person's request for a task goes to, as Settings › AI chose it, made as they ask: nil for this
    /// Mac's, or why the request can't go. Without it, every request is made on this Mac.
    var requestEngine: (@MainActor (DerivedTextOperation) -> Result<(any ChosenEngine)?, GenerationError>)? = nil
    /// The engines a person may choose for one request for a task, as its With menu lists them. Without it, no With
    /// menu is offered.
    var engineChoices: (@MainActor (DerivedTextOperation) -> [RequestEngineOption])? = nil
    /// Whether those engines offer more than this Mac's, told without naming their models, as the panel asks each time
    /// it draws. Without it, the engines are counted.
    var offersEngineChoice: (@MainActor (DerivedTextOperation) -> Bool)? = nil
    /// The engine a person's request for a task goes to where they chose a provider for it, made as they ask, or why
    /// the request can't go. Without it, such a request is made on this Mac.
    var providerEngine: (@MainActor (DerivedTextOperation, ProviderPreset.ID)
        -> Result<any ChosenEngine, GenerationError>)? = nil
}

/// A column of derived text beside the preview: the text recognized in an image, or a translation.
enum ResultColumn: Equatable, Sendable {
    /// The text recognized in an image.
    case text
    /// A translation of a clip's text.
    case translation
}

/// What the store said it kept of an item's text or translation, once it has said: for the content it was asked about,
/// the result it kept of exactly that content, or nil where it kept none.
struct KeptResult: Equatable {
    let source: ContentRef
    let result: DerivedText?

    /// Whether this is what the store said of exactly `ref`'s content.
    func isRead(for ref: ContentRef) -> Bool {
        source == ref && (result?.source ?? ref) == ref
    }
}

/// What the result columns show for an item, worked out from the jobs and endings the coordinator knows of and from
/// what the store kept of exactly this content, apart from the panel's selection and preview.
@MainActor
enum ResultColumnContents {
    /// What a column shows; the saved result behind it while there is text to take; and what made what the store kept,
    /// where that is what the column shows, as people see the engine. `keptBy` is nil where the column shows what the
    /// library knows of, or nothing made: `DerivedTextCoordinator.engineName(for:operation:)` names that.
    typealias Contents<Column> = (column: Column, result: DerivedText?, keptBy: String?)

    /// What the text column shows for an image, and the saved result behind it when that is what it shows. Until
    /// `kept` is what the store said of exactly this image, the column is still reading. A recognition that failed
    /// leaves what was made before, in this session or an earlier one, and says so while it is the latest
    /// recognition's ending.
    static func text(for ref: ContentRef, in derivedText: DerivedTextCoordinator,
                     kept: KeptResult?) -> Contents<TextColumn> {
        if let question = derivedText.question(for: ref, operation: .extractText) {
            return (.asking(question), nil, nil)
        }
        let savedIsRead = kept?.isRead(for: ref) == true
        let saved = savedIsRead ? kept?.result : nil
        // A recognition made in the background for a copy shows nothing until its text is made: the column offers to
        // extract it, which takes it over. One made for the card the column shows is shown as the person's is.
        if let job = derivedText.job(for: ref, operation: .extractText), job.priority > .automatic {
            return (.recognizing(job.snapshot), nil, nil)
        }
        let made: (column: TextColumn, result: DerivedText?)
        switch derivedText.outcome(for: ref, operation: .extractText) {
        // Recognition on this Mac ends whole or not at all, so the text being saved is whole.
        case .saving(let text, let request, _)?:
            made = (.text(text, keepsLineBreaks: request.keepsLineBreaks, status: .complete), nil)
        case .saved(let result)?: made = shown(result)
        case .noText?: made = (.noText, nil)
        case .notSaved(let text, let request, _)?:
            made = (.unsaved(text, keepsLineBreaks: request.keepsLineBreaks), nil)
        case .failed(let error)?:
            guard savedIsRead else { return (.loading, nil, nil) }
            guard let saved else {
                // Tried again once the store has said it kept none.
                let isWaiting = derivedText.isWaitingToStart(ref, operation: .extractText)
                return (isWaiting ? .loading : .failed(error), nil, nil)
            }
            // What was kept stays, named for what made it rather than for the recognition that failed.
            let kept = shown(saved)
            let isLatest = derivedText.showsLatestEnding(for: ref, operation: .extractText)
            return (isLatest ? .failedAgain(kept.column, error) : kept.column, kept.result, saved.engine)
        case nil:
            guard savedIsRead else { return (.loading, nil, nil) }
            if let saved {
                let kept = shown(saved)
                return (kept.column, kept.result, saved.engine)
            }
            // Text the person asked for starts once the store has said it kept none.
            return (derivedText.isWaitingToStart(ref, operation: .extractText) ? .loading : .notStarted, nil, nil)
        }
        guard let failure = derivedText.failure(for: ref, operation: .extractText) else {
            return (made.column, made.result, nil)
        }
        return (.failedAgain(made.column, failure), made.result, nil)
    }

    /// What the column shows of a result made or kept, and the result behind it while there is text to take: an image
    /// kept as having no text says so, with nothing to take.
    private static func shown(_ result: DerivedText) -> (column: TextColumn, result: DerivedText?) {
        guard !result.text.isEmpty else { return (.noText, nil) }
        return (.text(result.text, keepsLineBreaks: result.keepsLineBreaks, status: result.status), result)
    }

    /// What the translation column shows for a text or an image, and the saved result behind it when that is what it
    /// shows. Until `kept` is what the store said of exactly this item, the column is still reading. `isImage` says
    /// whether the item is an image, whose missing text is said as an image's. A translation that failed leaves what
    /// was made before, in this session or an earlier one, and says so while it is the latest translation's ending.
    static func translation(for ref: ContentRef, isImage: Bool, in derivedText: DerivedTextCoordinator,
                            kept: KeptResult?) -> Contents<TranslationColumn> {
        if let question = derivedText.question(for: ref, operation: .translate) {
            return (.asking(question), nil, nil)
        }
        let savedIsRead = kept?.isRead(for: ref) == true
        let saved = savedIsRead ? kept?.result : nil
        if let job = derivedText.job(for: ref, operation: .translate) {
            let into = derivedText.runningRequest(for: ref, operation: .translate)?.targetLanguage
            return (.translating(job.snapshot, into: into), nil, nil)
        }
        // The text in an image is recognized first, as soon as this Mac's lane has room.
        if let target = derivedText.translationWaitingForText(ref) {
            let hasStarted = derivedText.job(for: ref, operation: .extractText)?.hasStarted == true
            return (.recognizingText(into: target.translationCode, hasStarted: hasStarted), nil, nil)
        }
        let made: (column: TranslationColumn, result: DerivedText?)
        switch derivedText.outcome(for: ref, operation: .translate) {
        case .saving(let text, let request, let status)?:
            made = (.translation(text, into: request.targetLanguage, status: status), nil)
        case .saved(let result)?: made = (translationColumn(showing: result), result)
        case .noText?:
            let into = derivedText.shownRequest(for: ref, operation: .translate)?.targetLanguage
            made = (isImage ? .noTextInImage(into: into) : .nothingToTranslate(into: into), nil)
        case .notSaved(let text, let request, let status)?:
            made = (.unsaved(text, into: request.targetLanguage, status: status), nil)
        case .failed(let error)?:
            let asked = derivedText.failedRequest(for: ref, operation: .translate)?.targetLanguage
            guard savedIsRead else { return (.loading, nil, nil) }
            guard let saved else {
                // Tried again once the store has said it kept none.
                let isWaiting = derivedText.isWaitingToStart(ref, operation: .translate)
                return (isWaiting ? .loading : .failed(error, asked: asked), nil, nil)
            }
            // What was kept stays, named for what made it rather than for the translation that failed.
            let kept = translationColumn(showing: saved)
            let isLatest = derivedText.showsLatestEnding(for: ref, operation: .translate)
            return (isLatest ? .failedAgain(kept, error, asked: asked) : kept, saved, saved.engine)
        case nil:
            guard savedIsRead else { return (.loading, nil, nil) }
            if let saved { return (translationColumn(showing: saved), saved, saved.engine) }
            // A translation the person asked for starts once the store has said it kept none.
            return (derivedText.isWaitingToStart(ref, operation: .translate) ? .loading : .notStarted, nil, nil)
        }
        guard let failure = derivedText.failure(for: ref, operation: .translate) else {
            return (made.column, made.result, nil)
        }
        let asked = derivedText.failedRequest(for: ref, operation: .translate)?.targetLanguage
        return (.failedAgain(made.column, failure, asked: asked), made.result, nil)
    }

    private static func translationColumn(showing result: DerivedText) -> TranslationColumn {
        .translation(result.text, into: result.targetLanguage, status: result.status)
    }
}

/// What a card in quick access or a row in the Library says of what was made of its item: worked out from the jobs and
/// endings the coordinator knows of, and from what the store kept of the items it was asked about (`kept`), once it
/// has answered for them (`answered`). A job is told apart as waiting or running by whether it started, which changes
/// once, so that a surface doesn't follow every snapshot it publishes.
@MainActor
enum ResultMarks {
    /// What an item says of the text in its image: a recognition under way or waiting its turn, text made or kept,
    /// or why making it failed. Nothing for an item that isn't an image, an image whose text was never made, or one
    /// with none in it.
    static func text(for ref: ContentRef, kind: ContentKind, in derivedText: DerivedTextCoordinator,
                     kept: [ContentRef: DerivedTextSummary], answered: Set<ContentRef>) -> StripTextMark? {
        guard kind == .image else { return nil }
        let (job, outcome) = derivedText.cardState(for: ref, operation: .extractText)
        // A recognition made in the background, for a copy or for the card a column shows, isn't shown until it is
        // made.
        if let job, job.priority == .user { return job.hasStarted ? .recognizing : .waiting }
        // Text cut off at its length limit is text, as it is when made in this showing; an image kept as having no text
        // has none.
        let isKept = kept[ref]?.hasText == true
        switch outcome {
        case .saving?, .saved?, .notSaved?: return .hasText
        // A failure leaves what was kept from before, which the store is asked for first: text, or that the image has
        // none, which marks nothing, as when it is found in this showing.
        case .failed(let error)?:
            if let summary = kept[ref] { return summary.hasText ? .hasText : nil }
            return answered.contains(ref) ? .failed(error.shownMessage) : nil
        case .noText?: return nil
        case nil: return isKept ? .hasText : nil
        }
    }

    /// What an item says of the translation of its text, or of the text in its image: one under way or waiting its
    /// turn, waiting for the image's text to be recognized included, one made or kept from before, whole or stopped
    /// part way, or why making it failed. Nothing for an item that can't be translated, one never translated, or one
    /// with nothing in it to translate.
    static func translation(for ref: ContentRef, kind: ContentKind, in derivedText: DerivedTextCoordinator,
                            kept: [ContentRef: DerivedTextSummary],
                            answered: Set<ContentRef>) -> StripTranslationMark? {
        func made(_ status: DerivedTextStatus, into language: String?) -> StripTranslationMark {
            status == .complete ? .translated(into: language) : .stopped
        }
        guard QuickAccessState.isTranslatable(kind) else { return nil }
        let (job, outcome) = derivedText.cardState(for: ref, operation: .translate)
        // A translation made in the background, for a copy or for the card a column shows, isn't shown until it is
        // made.
        if let job, job.priority == .user {
            guard job.hasStarted else { return .waiting }
            let into = derivedText.runningRequest(for: ref, operation: .translate)?.targetLanguage
            return .translating(into: into)
        }
        // A translation of the text in an image waits for the text to be recognized.
        if derivedText.translationWaitingForText(ref) != nil { return .waiting }
        let before = kept[ref].map { made($0.status, into: $0.targetLanguage) }
        switch outcome {
        case .saving(_, let request, let status)?, .notSaved(_, let request, let status)?:
            return made(status, into: request.targetLanguage)
        case .saved(let result)?: return made(result.status, into: result.targetLanguage)
        // A failure leaves the translation kept from before, which the store is asked for first.
        case .failed(let error)?:
            guard answered.contains(ref) else { return nil }
            return before ?? .failed(error.shownMessage)
        case .noText?: return nil
        case nil: return before
        }
    }
}

/// Where a result column's text is made, or was, as the column's words name it: on this Mac, or by a cloud model,
/// by its name once that is known.
enum ColumnEngine: Equatable {
    case onThisMac
    case cloud(String?)

    /// The engine a result names as the one that made it: this Mac's, or a cloud model, by its name where it has one.
    init(named engine: String?) {
        guard let engine, engine != GenerationInfo.onThisMac else {
            self = .onThisMac
            return
        }
        self = .cloud(engine == GenerationInfo.cloudModel ? nil : engine)
    }

    /// Where, as the words put it after what was done: "on this Mac", "with Claude Haiku 5.5", or "with a cloud model".
    var phrase: String {
        switch self {
        case .onThisMac: "on this Mac"
        case .cloud(let name?): "with \(name)"
        case .cloud(nil): "with a cloud model"
        }
    }

    /// The same, said on its own: "On this Mac", "With Claude Haiku 5.5".
    var title: String { phrase.prefix(1).uppercased() + phrase.dropFirst() }

    /// What a request says until the provider of the cloud model it went to has taken it: "Sending to Claude Haiku
    /// 5.5…", or "Sending to a cloud model…". Nil on this Mac, which sends nothing.
    var sending: String? {
        switch self {
        case .onThisMac: nil
        case .cloud(let name?): "Sending to \(name)…"
        case .cloud(nil): "Sending to a cloud model…"
        }
    }
}

/// What a cloud model's result took, as its provider counted it, and about what that cost.
enum UsageWords {
    /// "1,180 tokens, about $0.001", or "1,180 tokens": the tokens the provider counted, in and out, and what they cost
    /// at `price`, priced only where it counted both, as the month's estimate is. Nil where it counted none.
    static func describe(_ usage: GenerationUsage, price: ModelPrice?) -> String? {
        guard usage.inputTokens != nil || usage.outputTokens != nil else { return nil }
        let count = (usage.inputTokens ?? 0) + (usage.outputTokens ?? 0)
        let tokens = count == 1 ? "1 token" : count.formatted(.number.locale(Locale(identifier: "en_US"))) + " tokens"
        guard let price, let input = usage.inputTokens, let output = usage.outputTokens else { return tokens }
        return tokens + ", " + CostEstimate.describe(price.cost(input: input, output: output))
    }

    /// What `result` took and cost, priced as the list prices the model it names: nil without a result, or for one
    /// whose engine counted nothing, as this Mac's.
    static func describe(_ result: DerivedText?) -> String? {
        guard let result, let usage = result.usage else { return nil }
        return describe(usage, price: result.model.flatMap(ModelCatalog.price(ofModel:)))
    }
}

/// What a column offers beside why a request failed, where something other than trying again sets it right: Settings ›
/// AI, where a key is added again or another model chosen; this Mac, which makes it instead; the page of the provider's
/// account where credit is bought or a spending limit raised; or the system's download of the languages a translation
/// on this Mac needs. Only what a cloud model's provider says, what a cloud model can't take, and languages not
/// downloaded offer any.
enum FailureAction: Equatable {
    /// The provider didn't take the key, or there is none to send; or the model can't make it: the key can't use it, it
    /// is gone, or it can't take this much.
    case openAISettings
    /// The provider isn't available where the person is, the model declined, or the image or text is more than a cloud
    /// model, or the account in a minute, takes.
    case useOnThisMac
    /// The account has no credit left, or reached a spending limit, which its page, in a browser, sets right.
    case openAccountPage(AccountPage)
    /// A translation on this Mac needs these languages downloaded, which the system asks the person about.
    case downloadLanguages(TranslationPair)

    /// What `error` offers; nil where trying again is all there is to do, or nothing would make it.
    init?(_ error: GenerationError) {
        switch error.kind {
        case .keyRejected, .keyUnavailable, .accessDenied, .modelUnavailable, .inputTooLarge: self = .openAISettings
        case .regionUnavailable, .imageTooLongForCloud, .declined, .tooLargeForAccount: self = .useOnThisMac
        case .noCredit:
            guard let page = error.accountPage else { return nil }
            self = .openAccountPage(page)
        case .languageNotDownloaded:
            guard let pair = error.pair else { return nil }
            self = .downloadLanguages(pair)
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .openAISettings: "Open Settings › AI"
        case .useOnThisMac: "Use on This Mac"
        case .openAccountPage(let page):
            switch page.kind {
            case .billing: "Open Billing"
            case .spendingLimits: "Open Spending Limits"
            }
        case .downloadLanguages: "Download…"
        }
    }

    /// What its button's help tag says it does.
    var help: String {
        switch self {
        case .openAISettings: "Opens Settings › AI, where API keys are added and models chosen."
        case .useOnThisMac: "Makes it on this Mac, without changing Settings › AI."
        case .openAccountPage(let page):
            switch page.kind {
            case .billing: "Opens your \(page.provider.displayName) account's billing page in your browser."
            case .spendingLimits: "Opens your \(page.provider.displayName) account's spending limits in your browser."
            }
        case .downloadLanguages(let pair):
            "Asks macOS to download \(pair.source.displayName) and \(pair.target.displayName) for translating on this "
                + "Mac."
        }
    }

    /// What the column does for it.
    var command: QuickAccessCommand {
        switch self {
        case .openAISettings: .openAISettings
        case .useOnThisMac: .useOnThisMac
        case .openAccountPage(let page): .openAccountPage(page)
        case .downloadLanguages(let pair): .downloadLanguages(pair)
        }
    }
}

/// What the text column shows for the selected image.
enum TextColumn: Equatable {
    /// What was made before is still being read.
    case loading
    /// Nothing has been made of the image's text yet: the column offers to extract it.
    case notStarted
    /// The person is asked before the image goes to a cloud model, and nothing has started.
    case asking(SendQuestion)
    /// Recognition is waiting or under way.
    case recognizing(GenerationSnapshot)
    /// The image's text, made now or kept from before, line by line or in paragraphs as `keepsLineBreaks` says.
    case text(String, keepsLineBreaks: Bool, status: DerivedTextStatus)
    /// The text was made, but the library couldn't keep it.
    case unsaved(String, keepsLineBreaks: Bool)
    /// The image has no text.
    case noText
    case failed(GenerationError)
    /// Recognizing the image again failed and left what the column had: text, text the library couldn't keep, or that
    /// there was none. The column says so, and why.
    indirect case failedAgain(TextColumn, GenerationError)
}

extension TextColumn {
    /// How the text shown is laid out; nil without text.
    var keepsLineBreaks: Bool? {
        switch self {
        case .text(_, let keeps, _), .unsaved(_, let keeps): keeps
        case .failedAgain(let kept, _): kept.keepsLineBreaks
        case .loading, .notStarted, .asking, .recognizing, .noText, .failed: nil
        }
    }

    /// The whole text shown, made now or kept from before, whether or not the library could keep it. Nil for part of a
    /// text, as a stopped or cut-off one is, and without text.
    var wholeText: String? {
        switch self {
        case .text(let text, _, .complete), .unsaved(let text, _): text
        case .failedAgain(let kept, _): kept.wholeText
        case .text, .loading, .notStarted, .asking, .recognizing, .noText, .failed: nil
        }
    }
}

extension TranslationColumn {
    /// The column as it shows: beside a failure, Try Again counts down to `notBefore()`, when the wait holding the
    /// request it would send ends, whichever failure the column shows; with none, it may be pressed. Asked only where
    /// the column shows a failure.
    func waiting(until notBefore: () -> Date?) -> TranslationColumn {
        switch self {
        case .failed(var error, let asked):
            error.notBefore = notBefore()
            return .failed(error, asked: asked)
        case .failedAgain(let kept, var error, let asked):
            error.notBefore = notBefore()
            return .failedAgain(kept, error, asked: asked)
        case .loading, .notStarted, .asking, .translating, .translation, .unsaved, .nothingToTranslate,
             .recognizingText, .noTextInImage:
            return self
        }
    }
}

extension TextColumn {
    /// The column as it shows: beside a failure, Try Again counts down to `notBefore()`, when the wait holding the
    /// request it would send ends, whichever failure the column shows; with none, it may be pressed. Asked only where
    /// the column shows a failure.
    func waiting(until notBefore: () -> Date?) -> TextColumn {
        switch self {
        case .failed(var error):
            error.notBefore = notBefore()
            return .failed(error)
        case .failedAgain(let kept, var error):
            error.notBefore = notBefore()
            return .failedAgain(kept, error)
        case .loading, .notStarted, .asking, .recognizing, .text, .unsaved, .noText:
            return self
        }
    }
}

/// What the translation column shows for the selected clip.
enum TranslationColumn: Equatable {
    /// What was made before is still being read.
    case loading
    /// Nothing was translated yet: the column offers to translate.
    case notStarted
    /// The person is asked before the text, or the image, goes to a cloud model, and nothing has started.
    case asking(SendQuestion)
    /// Translation is waiting or under way, into the language with this code.
    case translating(GenerationSnapshot, into: String?)
    /// The translation, made now or kept from before, into the language with this code: whole, or as far as it got
    /// before it was stopped or cut off.
    case translation(String, into: String?, status: DerivedTextStatus)
    /// The text was translated, whole or as far as it got, but the library couldn't keep it.
    case unsaved(String, into: String?, status: DerivedTextStatus)
    /// There was nothing in the text to translate into the language with this code.
    case nothingToTranslate(into: String?)
    /// The text in an image is recognized first, to be translated into the language with this code: under way, or
    /// waiting its turn.
    case recognizingText(into: String?, hasStarted: Bool)
    /// A recognition found no text in the image to translate into the language with this code.
    case noTextInImage(into: String?)
    /// Nothing was made, and why, with the language it was asked for.
    case failed(GenerationError, asked: String?)
    /// Translating again came to nothing and left what the column had: why, and the language it was asked for.
    indirect case failedAgain(TranslationColumn, GenerationError, asked: String?)
}

extension TranslationColumn {
    /// The language the translation shown is in, or is being made in, by its code; nil without one.
    var language: String? {
        switch self {
        case .translating(_, let into), .translation(_, let into, _), .unsaved(_, let into, _),
             .nothingToTranslate(let into), .recognizingText(let into, _), .noTextInImage(let into),
             .failed(_, let into): into
        case .failedAgain(let kept, _, _): kept.language
        case .loading, .notStarted, .asking: nil
        }
    }

    /// The languages a translation on this Mac needs downloaded, where the column failed for want of them, whether or
    /// not it left what it had; nil otherwise.
    var languagesToDownload: TranslationPair? {
        switch self {
        case .failed(let error, _), .failedAgain(_, let error, _):
            error.kind == .languageNotDownloaded ? error.pair : nil
        case .loading, .notStarted, .asking, .translating, .translation, .unsaved, .nothingToTranslate,
             .recognizingText, .noTextInImage: nil
        }
    }

    /// The whole translation shown, made now or kept from before, whether or not the library could keep it. Nil for
    /// part of one, as a stopped one is, and without one.
    var wholeText: String? {
        switch self {
        case .translation(let text, _, .complete), .unsaved(let text, _, .complete): text
        case .failedAgain(let kept, _, _): kept.wholeText
        case .translation, .unsaved, .loading, .notStarted, .asking, .translating, .nothingToTranslate,
             .recognizingText, .noTextInImage, .failed: nil
        }
    }

    /// Translation is waiting or under way, the text in an image being recognized first included: it can be stopped.
    var isTranslating: Bool {
        switch self {
        case .translating, .recognizingText: true
        case .loading, .notStarted, .asking, .translation, .unsaved, .nothingToTranslate, .noTextInImage, .failed,
             .failedAgain: false
        }
    }

    /// The text in an image is recognized before it is translated, or waits its turn to be.
    var isRecognizingText: Bool {
        if case .recognizingText = self { return true }
        return false
    }

    /// The text in an image is being recognized, not waiting its turn: a line passes over the image.
    var isScanningForText: Bool {
        if case .recognizingText(_, true) = self { return true }
        return false
    }

    /// Why the latest translation failed, whether or not it left a translation from before; nil while it didn't.
    var failure: GenerationError? {
        switch self {
        case .failed(let error, _), .failedAgain(_, let error, _): error
        default: nil
        }
    }

    /// The latest translation failed, whether or not it left a translation from before: it can be tried again.
    var isFailed: Bool {
        switch self {
        case .failed, .failedAgain: true
        case .loading, .notStarted, .asking, .translating, .translation, .unsaved, .nothingToTranslate,
             .recognizingText, .noTextInImage: false
        }
    }

    /// The translation shown is part of one, stopped or cut off on its way.
    var isIncomplete: Bool {
        switch self {
        case .translation(_, _, let status), .unsaved(_, _, let status): status != .complete
        case .loading, .notStarted, .asking, .translating, .nothingToTranslate, .recognizingText, .noTextInImage,
             .failed, .failedAgain: false
        }
    }

    /// Whether Try Again, and ⌘T, make it again: it failed, or stopped part of the way.
    var offersTryAgain: Bool { isFailed || isIncomplete }

    /// The language a new try is to be in: the one that failed, or the one shown.
    var askedLanguage: String? {
        switch self {
        case .failed(_, let asked), .failedAgain(_, _, let asked): asked ?? language
        case .loading, .notStarted, .asking, .translating, .translation, .unsaved, .nothingToTranslate,
             .recognizingText, .noTextInImage: language
        }
    }
}

/// The languages translations are made in. `offered` is what Translation lists, a language in each of its regions, as
/// English is in two; empty until it is read, when any language may be offered.
enum TranslationTargets {
    /// The first language the person prefers that is offered, else English, in the region the person wants it in.
    static func first(of preferred: [String], offered: [Locale.Language] = []) -> Locale.Language {
        let first = preferred.map(Locale.Language.init(identifier:)).first { isOffered($0, offered) }
        return variant(of: first ?? Locale.Language(identifier: "en"), preferred: preferred, offered: offered)
    }

    /// The first such language other than `language`, else English; nil where that is `language` too.
    static func next(after language: Locale.Language, of preferred: [String],
                     offered: [Locale.Language] = []) -> Locale.Language? {
        let candidates = preferred.map(Locale.Language.init(identifier:)).filter { isOffered($0, offered) }
            + [Locale.Language(identifier: "en")]
        guard let next = candidates.first(where: { !$0.isSameLanguage(as: language) }) else { return nil }
        return variant(of: next, preferred: preferred, offered: offered)
    }

    /// The language translations are made in: the one fixed in Settings, else the one last chosen in the language
    /// menu, where Translation offers it; else the first the person prefers. Each in the region the person wants it in.
    static func target(fixed: String?, lastUsed: String?, preferred: [String],
                       offered: [Locale.Language]) -> Locale.Language {
        // Stored codes are not trusted: one that names no language is passed over, as quick access and Settings both
        // ask here.
        for chosen in [fixed, lastUsed].compactMap({ $0.flatMap(Self.code(of:)) }) {
            let language = Locale.Language(identifier: chosen)
            if isOffered(language, offered) { return variant(of: language, preferred: preferred, offered: offered) }
        }
        return first(of: preferred, offered: offered)
    }

    /// The languages to translate into as the language menu and Settings list them: the ones the person prefers that
    /// Translation offers, and English, then the others it offers, by name. Each is listed once, in the region the
    /// person wants it in.
    static func ordered(preferred: [String],
                        offered: [Locale.Language]) -> (preferred: [Locale.Language], others: [Locale.Language]) {
        var first: [Locale.Language] = []
        for language in preferred.map(Locale.Language.init(identifier:)) + [Locale.Language(identifier: "en")]
            where isOffered(language, offered) && !first.contains(where: { $0.isSameLanguage(as: language) }) {
            first.append(variant(of: language, preferred: preferred, offered: offered))
        }
        var others: [Locale.Language] = []
        for language in offered where !(first + others).contains(where: { $0.isSameLanguage(as: language) }) {
            others.append(variant(of: language, preferred: preferred, offered: offered))
        }
        others.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        return (first, others)
    }

    /// Whether translations can be made in `language`, as far as is known.
    static func isOffered(_ language: Locale.Language, _ offered: [Locale.Language]) -> Bool {
        offered.isEmpty || offered.contains { $0.isSameLanguage(as: language) }
    }

    /// The region translations into `language` are made in: the one the person's own list names for that language,
    /// where Translation offers it or nothing is known of what it offers; else the language's usual region where
    /// Translation offers that, as US English is for English; else the first it offers. British English and US English
    /// are downloaded apart.
    static func variant(of language: Locale.Language, preferred: [String],
                        offered: [Locale.Language]) -> Locale.Language {
        // The language alone, so that its usual region is the language's own, not that of a region named with it.
        let language = Locale.Language(identifier: language.translationCode)
        let wanted = preferred.map(Locale.Language.init(identifier:)).filter { $0.isSameLanguage(as: language) }
        let regions = offered.filter { $0.isSameLanguage(as: language) }
        guard let first = regions.first else { return wanted.first ?? language }
        for want in wanted {
            if let match = regions.first(where: { $0.region == want.region }) { return match }
        }
        let usual = Locale.Language(identifier: language.maximalIdentifier).region
        return regions.first { $0.region == usual } ?? first
    }

    /// A language's code as the language menu and kept translations name it, without a region: "zh-Hans", "en". Nil
    /// for one that names no language, as "zz" or "123" don't.
    static func code(of identifier: String) -> String? {
        let language = Locale.Language(identifier: identifier.trimmingCharacters(in: .whitespacesAndNewlines))
        guard language.languageCode?.isISOLanguage == true else { return nil }
        return language.translationCode
    }
}

/// The language menu: the languages translations can be made in, the ones the person prefers first.
struct TranslationLanguageMenu: Equatable {
    struct Item: Equatable {
        /// The language's code, as translations name it, without a region: "zh-Hans", "en".
        let code: String
        let name: String
        /// What translating the clip's text into it needs, where that is known and it needs anything.
        let note: Note?
        /// Whether it is the language the column shows, or else the one translations are made in.
        let isChosen: Bool

        /// What VoiceOver reads: the name, with what it needs after it, as in "Japanese, not downloaded".
        var spokenName: String { note.map { "\(name), \($0.spoken)" } ?? name }
    }

    /// What translating into a language needs, said after its name.
    enum Note: Equatable {
        /// Its languages are to be downloaded first.
        case notDownloaded
        /// This Mac can't translate between them.
        case notAvailable

        init?(_ status: TranslationPairStatus?) {
            switch status {
            case .needsDownload?: self = .notDownloaded
            case .unsupported?: self = .notAvailable
            case .installed?, nil: return nil
            }
        }

        var title: String {
            switch self {
            case .notDownloaded: "Not Downloaded"
            case .notAvailable: "Not Available on This Mac"
            }
        }

        var spoken: String {
            switch self {
            case .notDownloaded: "not downloaded"
            case .notAvailable: "not available on this Mac"
            }
        }
    }

    var preferred: [Item] = []
    var others: [Item] = []
}

enum QuickAccessPhase: Equatable {
    case loading, results, noContent, noResults, libraryUnavailable
}

enum IndexNotice: Equatable {
    case rebuilding, searchUnavailable
}

enum PreviewContent: Equatable {
    case text(String, isTruncated: Bool)
    case markdown(MarkdownPreviewDocument, isTruncated: Bool)
    case url(title: String?, address: String)
    case image(CGImage, pixelSize: CGSize)
    case files([FilePreviewReference])
    case info(kind: ContentKind, sourceApp: String?)
    case failed(PasteRefusal)
}

extension ContentKind {
    /// The kinds quick access filters by, in the toolbar's order.
    static let filters: [ContentKind] = [.text, .url, .image, .file]

    /// The kind's name in the toolbar.
    var filterTitle: String {
        switch self {
        case .text: "Text"
        case .url: "Links"
        case .image: "Images"
        case .file: "Files"
        case .other: "Other"
        }
    }
}

/// What the quick access panel lists, which row is selected, and what an action may
/// touch. Every load belongs to one query generation of the panel's paste session, so
/// results that arrive after the query, filters or session changed are dropped. Clip
/// details are the exception: they belong to the clip, not to a generation.
@MainActor @Observable
final class QuickAccessState {
    static let recentLimit = 200
    static let pageSize = 60
    nonisolated static let previewByteLimit = PreviewService.fullPreviewByteLimit
    /// The preview card is at most 760 pt wide, which is 1520 px at 2x.
    static let previewImagePixels = 1520
    /// Clip details read at once. Each read takes the whole clip through the store's one writer context, which a
    /// copy reads through as well, so a copy made just after the panel opens waits behind these few reads and
    /// not behind one for every frame.
    static let detailReadLimit = 2
    /// A clip joins the frequent wing once it was used this many times, the last time within `frequentWindow`.
    static let frequentMinimumUses: Int64 = 2
    static let frequentWindow: TimeInterval = 7_776_000      // 90 days
    /// The frequent wing lists at most this many clips.
    static let frequentLimit = 20
    /// The frequent clips read as a session starts, so that a type filter can take its first twenty from them.
    static let frequentCandidateLimit = 200

    private(set) var query = ""
    private(set) var kinds: Set<ContentKind> = []
    /// Which rows are listed; every opening starts on `.all`.
    private(set) var list: QuickAccessList = .all
    /// Lists only favorite memos; never on under `.all`.
    private(set) var favoritesOnly = false
    /// The collections in the sidebar's order, as read for this opening.
    private(set) var collections: [CollectionSummary] = []
    /// The collections could not be read for this opening.
    private(set) var collectionsUnavailable = false
    private(set) var selection = SelectionCoordinator()
    private(set) var phase = QuickAccessPhase.libraryUnavailable
    private(set) var indexNotice: IndexNotice?
    private(set) var isPreviewExpanded = false {
        // A column belongs to the preview, and closes with it however the preview closes.
        didSet { if !isPreviewExpanded { resultColumn = nil } }
    }
    /// The column beside the preview, while one is chosen. It shows only for a clip that has one, and stays chosen
    /// while the selection moves through clips that don't.
    private(set) var resultColumn: ResultColumn? {
        // What is made in the background for the card the column showed stops as the column closes.
        didSet {
            if resultColumn != .translation { dropTranslationWhileViewed() }
            if resultColumn != .text { dropTextWhileViewed() }
        }
    }
    /// Whether text recognized from now on keeps the image's line breaks or joins lines into paragraphs: the person's
    /// choice, which the panel gives as it opens and keeps as Keep Line Breaks changes it.
    private(set) var keepsLineBreaks = true
    /// What earlier jobs kept for the listed clips, read with the cards' details: the text in images and the
    /// translations of texts, how whole each is and its language.
    private(set) var keptResults: [DerivedTextOperation: [ContentRef: DerivedTextSummary]] = [:]
    /// The clips the store has said what it keeps for, for each operation, in this showing: until it has, a failure
    /// that a result kept from before may outweigh says nothing.
    private(set) var keptAnswered: [DerivedTextOperation: Set<ContentRef>] = [:]
    /// The clips whose kept results of each operation have been read for, or are being read for, in this showing.
    @ObservationIgnored private var keptAsked: [DerivedTextOperation: Set<ContentRef>] = [:]
    /// The engines a person chose for clips' text, and for their translations, with a With menu or Use on This Mac:
    /// each clip's requests of the kind go to its own, as Try Again's and another language's do, until the panel opens
    /// again.
    private var chosenEngines: [DerivedTextOperation: [ContentRef: EngineChoice]] = [:]
    /// The clip, and the column beside it, whose result was copied just now: the preview's bar says so for a moment,
    /// beside that result.
    private var copied: (ref: ContentRef, column: ResultColumn)?
    static let textCopiedNoteDuration: Duration = .seconds(1.5)
    @ObservationIgnored private var textCopiedNote: Task<Void, Never>?
    /// The texts saved as snippets in this showing: saving one again says it is there already.
    @ObservationIgnored private var savedTexts: Set<String> = []
    /// What the store kept of the previewed image's text, once it has said. Until it is what it said of the previewed
    /// image, the column is still reading.
    private var keptText: KeptResult?
    @ObservationIgnored private var readingSavedText: Task<Void, Never>?
    /// What the store kept of the previewed clip's translation, once it has said. Until it is what it said of the
    /// previewed clip, the column is still reading.
    private var keptTranslation: KeptResult?
    @ObservationIgnored private var readingSavedTranslation: Task<Void, Never>?
    /// The language last chosen from the language menu, by its code without a region: translations are made in it
    /// unless Settings fixes one. Nil until one is, and translations are made in the first language the person
    /// prefers.
    private var chosenTranslationTarget: String?
    /// Whether the card moved to while the translation column shows is translated in the background, as Settings'
    /// Translate automatically says; the panel gives it as it opens.
    var translatesAutomatically = false
    /// How long a card shows in the translation column before Translate automatically translates it, so cards passed
    /// over while moving through the list cost nothing.
    var viewedTranslationDelay: Duration = .milliseconds(600)
    /// The card the column shows whose translation is made in the background while it shows, or that the person asked
    /// for a translation of: it isn't translated in the background again until it is left.
    @ObservationIgnored private var viewedTranslation: ContentRef?
    @ObservationIgnored private var viewedTranslationWait: Task<Void, Never>?
    /// Whether the image card moved to while the text column shows has its text recognized in the background, as
    /// Settings' Extract text automatically says; the panel gives it as it opens.
    var extractsTextAutomatically = false
    /// How long an image card shows in the text column before Extract text automatically recognizes its text.
    var viewedTextDelay: Duration = .milliseconds(600)
    /// The image card the column shows whose text is recognized in the background while it shows, or whose text the
    /// person asked for: it isn't recognized in the background again until it is left.
    @ObservationIgnored private var viewedText: ContentRef?
    @ObservationIgnored private var viewedTextWait: Task<Void, Never>?
    /// The language Settings fixes translations in; nil for the last used one.
    private var fixedTranslationTarget: String?
    /// What the panel knows of the languages translations can be made in: those Translation offers, read again each
    /// time the panel opens and kept from one showing to the next, and the language of each clip's text and what
    /// translating from it needs, as read in this showing.
    private let translationLanguages: TranslationLanguageState
    private(set) var preview: PreviewContent?
    private(set) var isLoadingOriginalPreview = false
    private(set) var previewMessage: String?
    private(set) var failure: PasteRefusal?
    /// What the selected clip's last Save as Snippet, or its undo, came to. It belongs to that clip as `failure` does,
    /// and goes with it when the selection, the query or the filters change.
    private(set) var saveMessage: String?
    /// Whether the selected clip's last save made a snippet that Undo Save as Snippet may still remove.
    private(set) var canUndoSave = false
    /// What strip frames show of a clip beyond its title. Only clips still in the list keep one.
    private(set) var details: [ContentRef: ClipDetail] = [:]
    /// Whether the search was unfolded by hand or by typing, and has not been folded since.
    private(set) var isSearchUnfolded = false
    /// The app window this session would paste into, recorded as the panel opened. nil without a session.
    private(set) var pasteTarget: PasteTarget?
    /// What the checks allowed for the session's target when the session started: a paste, or why not. nil without
    /// a library.
    private(set) var directPaste: DirectPasteAvailability?
    /// The command the selected clip's last action is waiting on. Nothing has been written or sent for it.
    private(set) var commandReview: CommandReview?
    /// Called once an action has written the clipboard, whether it pasted, copied or copied instead.
    @ObservationIgnored var onCompleted: (@MainActor (QuickAccessCompletion) -> Void)?
    @ObservationIgnored var onShowPromptTemplate: (@MainActor (TemplateUseCoordinator) -> Void)?
    /// Called when a command review appears, is replaced or is dropped. An action that completes clears the review
    /// without this call, since the panel closes.
    @ObservationIgnored var onCommandReviewChanged: (@MainActor () -> Void)?
    /// Hides the panel for a paste, before the keystroke, without ending its session. Every action passes it on.
    @ObservationIgnored var dismissForPaste: (@MainActor () -> Void)?
    /// Whether Return or keypad Enter is down in the panel now. Every action passes it on: a paste asks just before
    /// the panel would hide, and copies instead while one is.
    @ObservationIgnored var returnIsDown: (@MainActor () -> Bool)?
    /// Called when the state collapses the preview itself, so the panel can restore its frame.
    @ObservationIgnored var onPreviewCollapsed: (@MainActor () -> Void)?
    /// Says a short message aloud for VoiceOver, such as when the listed collection goes away.
    @ObservationIgnored var announce: (@MainActor (String) -> Void)?

    @ObservationIgnored private let services: @MainActor () -> QuickAccessServices?
    /// This Mac's clock, which says whether the time a provider asked to wait has passed.
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var session: PasteSession?
    @ObservationIgnored private var isOpen = false
    /// The session a copy is running for; a reopened panel's session can copy at once.
    @ObservationIgnored private var copying: PasteSession?
    /// The action `commandReview` is for. Confirming sends it again with the review's confirmation.
    @ObservationIgnored private var reviewedAction: (target: CopyTarget, mode: PasteMode, delivery: PasteDelivery)?
    private var totalMatches = 0
    @ObservationIgnored private var previewedRef: ContentRef?
    @ObservationIgnored private var previewGeneration: UInt64 = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var loadingMore: Task<Void, Never>?
    @ObservationIgnored private var recentLoadSequence: UInt64 = 0
    /// Set once a page of the current generation added no rows; the generation asks for no more pages.
    private var pagingStopped = false
    @ObservationIgnored private var previewing: Task<Void, Never>?
    @ObservationIgnored private var loadingOriginalPreview: Task<Void, Never>?
    @ObservationIgnored private var saving = false
    @ObservationIgnored private var savedUndo: (
        ref: ContentRef,
        itemID: ItemID,
        memoID: UUID,
        fingerprint: Data,
        identity: StoreIdentity
    )?
    /// One read per clip whose detail is wanted, running or finished. A load that has finished stays listed
    /// while its clip is still requested, so a clip that cannot be read is not read again on every request.
    @ObservationIgnored private var detailLoads: [ContentRef: Task<Void, Never>] = [:]
    /// Requested clips that wait for a read, nearest the middle first, at the frame size in `detailFrameSize`.
    @ObservationIgnored private var waitingDetails: [ContentRef] = []
    @ObservationIgnored private var detailFrameSize = CGSize.zero
    /// Reads started and not yet returned. One that was cancelled still counts until it returns, since it
    /// keeps its place on the writer context until then.
    @ObservationIgnored private var detailReadsRunning = 0
    /// How many of the newest clips the band shows whole as the panel opens, for a frequent wing of so many clips
    /// before them: the wing leaves those clips out. nil lists no wing.
    @ObservationIgnored private var frequentWingFirstScreen: ((Int) -> Int)?
    /// The session's one read of the frequent wing's candidates, in rank order: each the row of its clip, or nil where
    /// the clip cannot show. nil without a wing to read.
    @ObservationIgnored private var frequentRead: Task<[QuickAccessRow?], Never>?
    /// The session's one read of the clips used from Keeptide last, which places them among the recent clips. nil
    /// without one.
    @ObservationIgnored private var recentUseRead: Task<RecentUses, Never>?
    /// The opening's read of the collections, or one asked for since.
    @ObservationIgnored private var collectionsRead: Task<Void, Never>?
    /// The list was changed, and VoiceOver is to hear which once its first page is in.
    @ObservationIgnored private var announcesList = false
    /// The clips and snippets moved to Recently Deleted from this showing, or on their way there. Every page leaves
    /// them out: a refresh that read the store before a move, the frequent wing read as the panel opened and an index
    /// that has not caught up yet would otherwise list them again.
    @ObservationIgnored private var hiddenFacets: Set<HiddenFacet> = []
    /// The snippets taken out of a collection in this showing, by collection: that collection's list leaves them out,
    /// for an index that has not caught up yet.
    @ObservationIgnored private var leftCollections: [CollectionID: Set<HiddenFacet>] = [:]

    private struct HiddenFacet: Hashable {
        let itemID: ItemID
        let facet: ContentFacet

        init(_ ref: ContentRef) {
            itemID = ref.itemID
            facet = ref.facet
        }
    }

    init(services: @escaping @MainActor () -> QuickAccessServices?,
         preferredLanguages: @escaping () -> [String] = { Locale.preferredLanguages },
         now: @escaping () -> Date = { Date() }) {
        self.services = services
        self.now = now
        translationLanguages = TranslationLanguageState(preferred: preferredLanguages)
    }

    /// The languages translations can be made in, a language in each of its regions, as Translation last listed them.
    var knownTranslationLanguages: [Locale.Language] { translationLanguages.known }

    /// An empty or invisible query with no filters, under `.all`, lists recent clips without the index.
    var showsRecentClips: Bool { list == .all && !favoritesOnly && ParsedQuery(query).isEmpty && kinds.isEmpty }

    var hasFiltersOrQuery: Bool { !query.isEmpty || !kinds.isEmpty || favoritesOnly }

    /// A list other than `.all` is listed.
    var hasList: Bool { list != .all }

    /// The search shows as its field rather than its icon while there is a query, and once it was unfolded until it
    /// is folded again.
    var isSearchExpanded: Bool { !query.isEmpty || isSearchUnfolded }

    /// A search has another page to fetch, so the last row listed is not the last there is. The frequent wing is no
    /// page of the search, so only the rows after it count.
    var hasMoreRows: Bool {
        !showsRecentClips && !pagingStopped && totalMatches > selection.rows.count - selection.frequentCount
    }

    /// What the panel offers for the selected row, or for the text beside it while the preview shows that.
    var actions: QuickAccessActions {
        resultColumnRef == nil ? actions(for: selection.selection)
            : textColumnRef != nil ? textActions : translationActions
    }

    /// What Return can do in this session, whatever clip is selected: the toolbar keeps room for the widest.
    var possibleActions: [QuickAccessActions] {
        ([nil] + [ContentKind.text, .url, .image, .file, .other]).map { kind in
            QuickAccessActions.make(target: pasteTarget, availability: directPaste, kind: kind)
        } + [textActions, translationActions]
    }

    /// What Return does with text made of the selected clip, such as the text recognized in an image.
    private var textActions: QuickAccessActions {
        QuickAccessActions.make(target: pasteTarget, availability: directPaste, kind: .text, takesText: true)
    }

    /// What Return does with the translation of the selected clip.
    private var translationActions: QuickAccessActions {
        QuickAccessActions.make(target: pasteTarget, availability: directPaste, kind: .text, takesText: true,
                                resultName: "Translation")
    }

    /// What the panel offers for a listed row, such as the one a right-click is on, which need not be the selected one.
    func actions(for ref: ContentRef?) -> QuickAccessActions {
        QuickAccessActions.make(target: pasteTarget, availability: directPaste,
                                kind: ref.flatMap { ref in selection.rows.first { $0.ref == ref } }?.kind)
    }

    /// The delivery Return and ⇧Return ask for. It is a paste only when the session started able to paste, so a
    /// panel that opened offering Copy keeps copying even once access arrives (decision 2). The paste service checks
    /// everything again before it sends.
    var preferredDelivery: PasteDelivery {
        if case .paste? = directPaste { .paste } else { .copy }
    }

    /// Records the front app window as the target, before the panel takes the keys, and lists recent clips.
    /// `firstScreen` says how many of the newest clips the band shows whole as it opens with a frequent wing of so
    /// many clips before them (`StripLayout.recentShownWhole`). With it the frequent wing leads the recent clips,
    /// without the clips the band shows whole; nil lists no wing.
    func open(frequentWingFirstScreen firstScreen: ((Int) -> Int)? = nil) {
        clearSaveStatus()
        savedTexts = []
        translationLanguages.showAgain(in: services()?.derivedText)
        keptResults = [:]
        keptAnswered = [:]
        keptAsked = [:]
        chosenEngines = [:]
        hiddenFacets = []
        leftCollections = [:]
        isOpen = true
        frequentWingFirstScreen = firstScreen
        query = ""
        kinds = []
        list = .all
        favoritesOnly = false
        announcesList = false
        isSearchUnfolded = false
        isPreviewExpanded = false
        selection = SelectionCoordinator()
        dropDetailsOfUnlistedRows()
        startSession(recordingTarget: true)
    }

    func close() {
        isOpen = false
        // Nobody is left to answer what the result columns asked: nothing they asked about is sent.
        services()?.derivedText?.putAwayQuestions()
        translationLanguages.cancelReads()
        checkingDownloadedPair?.cancel()
        checkingDownloadedPair = nil
        // A list changed just before closing is not announced later.
        announcesList = false
        cancelLoads()
        frequentRead?.cancel()
        frequentRead = nil
        recentUseRead?.cancel()
        recentUseRead = nil
        collectionsRead?.cancel()
        collectionsRead = nil
        detailLoads.values.forEach { $0.cancel() }
        detailLoads = [:]
        waitingDetails = []
        details = [:]
        session?.end()
        session = nil
        pasteTarget = nil
        directPaste = nil
        isPreviewExpanded = false
        preview = nil
        previewMessage = nil
        isLoadingOriginalPreview = false
        failure = nil
        dropCommandReview()
    }

    /// Settings cleared every saved result: what the panel read of them is forgotten, and an open panel reads the
    /// framed cards' marks and the open column's result again.
    func savedResultsCleared() {
        keptResults = [:]
        keptAnswered = [:]
        keptAsked = [:]
        guard isOpen else { return }
        let kinds = Dictionary(selection.rows.map { ($0.ref, $0.kind) }, uniquingKeysWith: { first, _ in first })
        let framed = Array(details.keys)
        readKeptResults(of: framed.filter { kinds[$0] == .image }, operation: .extractText)
        readKeptResults(of: framed.filter { kinds[$0].map(Self.isTranslatable) == true }, operation: .translate)
        readSavedText()
        readSavedTranslation()
    }

    /// The library opened or closed; an open panel reloads its current query. The new session keeps the target
    /// recorded as the panel opened, and the front window is not read again (decision 1). It reads the frequent wing
    /// again, from the library it now has.
    func servicesDidChange() {
        guard isOpen else { return }
        // What another library kept says nothing of this one's.
        keptResults = [:]
        keptAnswered = [:]
        keptAsked = [:]
        translationLanguages.showAgain(in: services()?.derivedText)
        startSession(recordingTarget: false)
    }

    /// A new copy or recorded history use reloads an activity-ordered list without moving the selection.
    func recentClipsChanged() {
        guard let services = services(), let generation = currentGeneration else { return }
        refreshing?.cancel()
        if showsRecentClips {
            let sequence = nextRecentLoadSequence()
            refreshing = Task {
                await loadRecent(services.repository, generation: generation, sequence: sequence, isRefresh: true)
            }
            return
        }
        // An empty All browse with a filter reads activity order from the index's usage mirror. The usage-store save
        // that sent this notification precedes that mirror, so catch it up before reading this same query generation.
        // A textual query remains relevance-ranked and does not move merely because a result was used.
        guard list == .all, ParsedQuery(query).isEmpty else { return }
        loading?.cancel()
        loading = nil
        loadingMore?.cancel()
        loadingMore = nil
        let request = searchRequest(generation: generation, offset: 0)
        let rowCount = max(Self.pageSize, selection.rows.count - selection.frequentCount)
        refreshing = Task {
            await loadSearch(services.search, request, refreshing: rowCount)
        }
    }

    func setQuery(_ text: String) {
        guard text != query else { return }
        query = text
        reload()
    }

    func toggleKind(_ kind: ContentKind) {
        if kinds.remove(kind) == nil { kinds.insert(kind) }
        reload()
    }

    /// Clears the type filter, as All Types does.
    func clearKinds() {
        guard !kinds.isEmpty else { return }
        kinds = []
        reload()
    }

    /// The name of the collection listed, for the toolbar and the empty states; nil for the other lists.
    var collectionName: String? {
        guard case .collection(let id) = list else { return nil }
        return collections.first { $0.id == id }?.name
    }

    /// Lists another set of rows. The query and the type filter stay and run again over it; Favorites Only is
    /// cleared on the way to `.all`. The preview folds, the save status goes, and the first row is selected.
    func setList(_ list: QuickAccessList) {
        guard isOpen, list != self.list else { return }
        self.list = list
        if list == .all { favoritesOnly = false }
        collapsePreview()
        reload()
        // VoiceOver hears the list and how many it holds once its first page is in.
        announcesList = true
    }

    /// Lists only favorite memos, or every memo again. Under `.all` the list changes to `.snippets` first, since
    /// only memos can be favorites.
    func toggleFavoritesOnly() {
        guard isOpen else { return }
        if !favoritesOnly, list == .all {
            list = .snippets
            // The list changed, so VoiceOver hears which and how many it holds, as after any change of list.
            announcesList = true
        }
        favoritesOnly.toggle()
        collapsePreview()
        reload()
    }

    /// The Library changed the collections: they are read again, and a listed collection that is gone gives way
    /// to `.snippets`.
    func collectionsDidChange() {
        guard isOpen else { return }
        readCollections()
    }

    /// Changes what a listed clip's rows say, such as that it was saved, without reloading the list.
    func updateRow(ref: ContentRef, _ change: (inout QuickAccessRow) -> Void) {
        selection.updateRows(of: ref, change)
    }

    /// Folds the preview, as a change of list does, and tells the panel.
    private func collapsePreview() {
        guard isPreviewExpanded else { return }
        isPreviewExpanded = false
        onPreviewCollapsed?()
    }

    /// Reads the collections for this opening, or again after the Library changed them. A listed collection that is
    /// gone gives way to `.snippets`, and VoiceOver hears why.
    private func readCollections() {
        collectionsRead?.cancel()
        guard let reader = services()?.collections else {
            collections = []
            collectionsUnavailable = false
            collectionsRead = nil
            return
        }
        collectionsRead = Task {
            let read = try? await reader.collections()
            guard !Task.isCancelled, isOpen else { return }
            collections = read ?? []
            collectionsUnavailable = read == nil
            // A read that fails says nothing about the listed collection; only one that succeeds without it does.
            if let read, case .collection(let id) = list, !read.contains(where: { $0.id == id }) {
                setList(.snippets)
                // Why the list changed is what VoiceOver says, without the new list's count after it.
                announcesList = false
                announce?("Collection removed")
            }
        }
    }

    func unfoldSearch() {
        isSearchUnfolded = true
    }

    /// Folding an empty search changes nothing in the list.
    func foldSearch() {
        isSearchUnfolded = false
    }

    /// Clears the query, the filters and the list, and folds the search, as Escape does.
    func clearQueryAndFilters() {
        isSearchUnfolded = false
        guard hasFiltersOrQuery || hasList else { return }
        query = ""
        kinds = []
        list = .all
        favoritesOnly = false
        reload()
    }

    /// Reads the detail of each requested clip that has none yet, `detailReadLimit` at a time in the order
    /// given, which is nearest the middle first, and stops reading the clips no longer requested. `frameSize`
    /// is in pixels. A clip's stored content never changes, so its detail belongs to the clip and not to the
    /// query generation it was asked for under: it applies for as long as the row is in the list. A clip
    /// that is not in the list is ignored.
    func loadDetails(for refs: [ContentRef], frameSize: CGSize) {
        guard isOpen, services()?.preview != nil else { return }
        let requested = Set(refs)
        for ref in detailLoads.keys where !requested.contains(ref) {
            detailLoads.removeValue(forKey: ref)?.cancel()
        }
        waitingDetails = refs.filter { details[$0] == nil && detailLoads[$0] == nil }
        detailFrameSize = frameSize
        startDetailReads()
        let kinds = Dictionary(selection.rows.map { ($0.ref, $0.kind) }, uniquingKeysWith: { first, _ in first })
        // The links framed whose details were read before have their previews asked for here; the others as theirs are.
        if let linkPreviews = services()?.linkPreviews {
            for ref in refs where kinds[ref] == .url {
                if let link = details[ref]?.wholeLink { linkPreviews.request(link) }
            }
        }
        readKeptResults(of: refs.filter { kinds[$0] == .image }, operation: .extractText)
        readKeptResults(of: refs.filter { kinds[$0].map(Self.isTranslatable) == true }, operation: .translate)
    }

    /// Reads, in one go, what earlier jobs of the operation kept for the framed clips not asked about yet, for their
    /// cards: the text in images, or the translations of texts.
    private func readKeptResults(of refs: [ContentRef], operation: DerivedTextOperation) {
        guard let derivedText = services()?.derivedText, let asking = session else { return }
        let asked = refs.filter { keptAsked[operation]?.contains($0) != true }
        guard !asked.isEmpty else { return }
        keptAsked[operation, default: []].formUnion(asked)
        Task { [weak self] in
            let kept = await derivedText.savedSummaries(of: asked, operation: operation)
            // Another showing, or another library, asks for itself.
            guard let self, isOpen, session === asking else { return }
            guard let kept else {
                // Unread, they are asked about again with the cards' next details.
                keptAsked[operation]?.subtract(asked)
                return
            }
            if !kept.isEmpty { keptResults[operation, default: [:]].merge(kept) { _, read in read } }
            keptAnswered[operation, default: []].formUnion(asked)
        }
    }

    /// Starts the next waiting reads while fewer than `detailReadLimit` run; each read starts the next as it
    /// returns.
    private func startDetailReads() {
        guard isOpen, let service = services()?.preview else { return }
        while detailReadsRunning < Self.detailReadLimit, !waitingDetails.isEmpty {
            let ref = waitingDetails.removeFirst()
            guard details[ref] == nil, detailLoads[ref] == nil,
                  let kind = selection.rows.first(where: { $0.ref == ref })?.kind else { continue }
            detailReadsRunning += 1
            let frameSize = detailFrameSize
            detailLoads[ref] = Task {
                let detail = try? await service.detail(for: ref, kind: kind, frameSize: frameSize)
                self.detailReadsRunning -= 1
                if let detail, !Task.isCancelled, self.selection.rows.contains(where: { $0.ref == ref }) {
                    self.details[ref] = detail
                    // A link framed has its page's preview asked for once its address is known.
                    if kind == .url, let link = detail.wholeLink { self.services()?.linkPreviews?.request(link) }
                }
                self.startDetailReads()
            }
        }
    }

    /// Selects a listed row. A clip listed in both wings is two rows, and each is selected on its own. Selecting the
    /// row already selected, as a second click on its card does, keeps what its save came to.
    func select(_ id: QuickAccessRow.ID) {
        let selected = selection.selectedID
        selection.select(id)
        guard selection.selectedID == selected else { return selectionChanged() }
        failure = nil
        followSelection()
    }

    @discardableResult
    func moveSelection(by offset: Int) -> SelectionMove {
        let move = selection.move(by: offset)
        guard move == .moved else { return move }
        selectionChanged()
        if let selected = selection.selectedID, let index = selection.rows.firstIndex(where: { $0.id == selected }) {
            loadMoreIfNeeded(visibleRow: index)
        }
        return move
    }

    /// Whether the preview is split for the column chosen beside it, in the plain preview's place and size, with an
    /// image's text beside the image. A clip that has no such column shows its preview alone in the same card, so the
    /// card stays where it is while the selection moves.
    var isPreviewSplit: Bool {
        resultColumn != nil && isPreviewExpanded && services()?.derivedText != nil
    }

    /// The image whose text the column shows: the selected clip, while the preview is split and the clip is an image.
    var textColumnRef: ContentRef? {
        guard isPreviewSplit, resultColumn == .text, let row = selection.selectedRow, row.kind == .image else {
            return nil
        }
        return row.ref
    }

    /// The clip whose translation the column shows: the selected clip, while the preview is split for translations
    /// and the clip is a text, or an image whose text is translated.
    var translationColumnRef: ContentRef? {
        guard isPreviewSplit, resultColumn == .translation, let row = selection.selectedRow,
              Self.isTranslatable(row.kind) else { return nil }
        return row.ref
    }

    /// How long is left before the selected clip's request for `operation` may be sent again, as Try Again, ⌘T and
    /// ⇧⌘T ask for it, where the provider it goes to turned it away for too many requests and said how long to wait;
    /// nil where it may be sent now, as to another engine. The column needn't show it: asked for meanwhile, the column
    /// shows why and how long is left, and sends nothing.
    func tooSoonToTryAgain(_ operation: DerivedTextOperation) -> Duration? {
        guard let row = selection.selectedRow else { return nil }
        return waitHolding(operation, of: row)?.waitLeft(at: now())
    }

    /// How long is left before translating the selected clip into `language`, or with none into the language Try Again
    /// asks for, may be asked for, where the provider it goes to turned that translation away for too many requests.
    /// Another language, or another engine, is a new request, which goes.
    func tooSoonToTranslate(into language: Locale.Language?) -> Duration? {
        guard let row = selection.selectedRow else { return nil }
        return waitHolding(.translate, of: row, into: language)?.waitLeft(at: now())
    }

    /// How long is left before the selected clip's request for `operation` may go where `choice` sends it, as a With
    /// menu chose it, where that provider turned it away for too many requests; nil for another engine.
    func tooSoon(_ operation: DerivedTextOperation, choosing choice: EngineChoice) -> Duration? {
        guard let row = selection.selectedRow else { return nil }
        return waitHolding(operation, of: row, choosing: choice)?.waitLeft(at: now())
    }

    /// The wait that holds `row`'s request for `operation`, made with `choice`, else with the engine its requests go to
    /// now, and for a translation into `language`, else the one Try Again asks for; nil where it may be sent now. An
    /// image translated with a cloud model is read first, where its text isn't known, by the engine that reads its
    /// text, unless the model reads it and translates in one request; with this Mac's, here.
    private func waitHolding(_ operation: DerivedTextOperation, of row: QuickAccessRow,
                             into language: Locale.Language? = nil,
                             choosing choice: EngineChoice? = nil) -> GenerationError? {
        guard let derivedText = services()?.derivedText else { return nil }
        let isImageTranslation = operation == .translate && row.kind == .image
        // Most clips have no wait: their engines needn't be made.
        guard derivedText.hasWaits(for: row.ref, operation: operation)
                || isImageTranslation && derivedText.hasWaits(for: row.ref, operation: .extractText) else { return nil }
        // A With menu's choice names its provider, whether or not its engine can be made.
        let engine: (any ChosenEngine)?
        let providers: Set<ProviderPreset.ID>
        switch choice {
        case .cloud(let provider)?:
            engine = if case .success(let made)? = services()?.providerEngine?(operation, provider) { made } else { nil }
            providers = [provider]
        case .onThisMac?:
            (engine, providers) = (nil, [])
        case nil:
            engine = chosenEngine(for: operation, of: row.ref)
            providers = DerivedTextCoordinator.providers(of: engine)
        }
        guard operation == .translate else {
            return derivedText.waitingFailure(for: row.ref, operation: operation, sendingTo: providers)
        }
        let target = requestedTarget(language, for: row, derivedText)
        guard isImageTranslation else {
            return derivedText.waitingFailure(for: row.ref, operation: .translate, sendingTo: providers, into: target)
        }
        let readsHere = (choice ?? self.choice(for: .translate, of: row.ref)) == .onThisMac
        let reader = readsFirst(row.ref) && !readsHere ? chosenEngine(for: .extractText, of: row.ref) : nil
        return derivedText.waitingFailure(translatingImage: row.ref, into: target, recognizingWith: reader,
                                          translatingWith: engine, sendingTo: providers)
    }

    /// The language translating `row` asks for: `language`; else, as Try Again asks for it, after a translation into
    /// the language its text is in already, the next one, else the language that failed or the one shown, else the
    /// one translations are made in; in the region the person wants it in. A column not open for `row` shows, once it
    /// opens, the request under way, else the latest one's ending.
    private func requestedTarget(_ language: Locale.Language?, for row: QuickAccessRow,
                                 _ derivedText: DerivedTextCoordinator) -> Locale.Language {
        let isShown = translationColumnRef == row.ref
        let column = isShown ? translationColumnContents?.column : nil
        let asked = isShown ? column?.askedLanguage
            : derivedText.runningRequest(for: row.ref, operation: .translate)?.targetLanguage
                ?? derivedText.failedRequest(for: row.ref, operation: .translate)?.targetLanguage
                ?? derivedText.shownRequest(for: row.ref, operation: .translate)?.targetLanguage
        var target = language ?? asked.map(Locale.Language.init(identifier:)) ?? translationTarget
        if language == nil, case .failed(let error, _)? = column, error.kind == .alreadyInTargetLanguage,
           let next = translationTarget(after: target) {
            target = next
        }
        return translationLanguages.variant(of: target)
    }

    /// How long is left before choosing the language with `code` from a language menu may translate the selected clip,
    /// where it asks for the translation that waits (`tooSoonToTranslate(into:)`); nil where choosing it makes nothing,
    /// as for a translation in it shown or under way.
    func tooSoonToChooseLanguage(_ code: String) -> Duration? {
        guard let code = TranslationTargets.code(of: code), let row = selection.selectedRow,
              let derivedText = services()?.derivedText else { return nil }
        let language = translationLanguages.variant(of: Locale.Language(identifier: code))
        guard !showsTranslation(of: row, into: language, derivedText) else { return nil }
        return tooSoonToTranslate(into: language)
    }

    /// Whether the column shows a translation of `row` into `language`, whole or under way, which choosing that
    /// language leaves as it is. One made in the background becomes the person's, made again as theirs.
    private func showsTranslation(of row: QuickAccessRow, into language: Locale.Language,
                                  _ derivedText: DerivedTextCoordinator) -> Bool {
        let isBackground = derivedText.job(for: row.ref, operation: .translate).map { $0.priority < .user } ?? false
        guard !isBackground, let column = translationColumn, column.isTranslating || column.wholeText != nil else {
            return false
        }
        return column.language.map(Locale.Language.init(identifier:))?.isSameLanguage(as: language) == true
    }

    /// Shows `column` for the selected clip without asking for anything: what was made of it, or why making it failed
    /// and how long is left, shows as it is.
    func showResultColumn(_ column: ResultColumn) {
        guard let row = selection.selectedRow, services()?.derivedText != nil else { return }
        switch column {
        case .text:
            guard row.kind == .image else { return }
        case .translation:
            guard Self.isTranslatable(row.kind) else { return }
            readTranslationLanguages()
        }
        openResultColumn(column)
    }

    /// What a card says of the text in its image: a recognition under way or waiting its turn, text made or kept,
    /// or why making it failed. Nothing for a clip that isn't an image, an image whose text was never made, or one
    /// with none in it.
    func textMark(for row: QuickAccessRow) -> StripTextMark? {
        textMarker()(row)
    }

    /// `textMark(for:)` for many rows at once, as the panel asks for every card, with the library's coordinator
    /// looked up once. A job is told apart as waiting or running by whether it started, which changes once, so the
    /// panel doesn't follow every snapshot it publishes.
    func textMarker() -> (QuickAccessRow) -> StripTextMark? {
        guard let derivedText = services()?.derivedText else { return { _ in nil } }
        let kept = keptResults[.extractText] ?? [:]
        let answered = keptAnswered[.extractText] ?? []
        return { row in
            ResultMarks.text(for: row.ref, kind: row.kind, in: derivedText, kept: kept, answered: answered)
        }
    }

    /// What a card says of the translation of its text, or of the text in its image: one under way or waiting its turn,
    /// waiting for the image's text to be recognized included, one made or kept from before, whole or stopped part way,
    /// or why making it failed. Nothing for a clip that can't be translated, one never translated, or one with nothing
    /// in it to translate.
    func translationMark(for row: QuickAccessRow) -> StripTranslationMark? {
        translationMarker()(row)
    }

    /// `translationMark(for:)` for many rows at once, as `textMarker()` is for the text in images.
    func translationMarker() -> (QuickAccessRow) -> StripTranslationMark? {
        guard let derivedText = services()?.derivedText else { return { _ in nil } }
        let kept = keptResults[.translate] ?? [:]
        let answered = keptAnswered[.translate] ?? []
        return { row in
            ResultMarks.translation(for: row.ref, kind: row.kind, in: derivedText, kept: kept, answered: answered)
        }
    }

    /// Whether the selected clip is an image whose text the preview can show beside it.
    var offersTextInImage: Bool {
        selection.selectedRow?.kind == .image && canRecognizeText
    }

    /// Loads the previews of links' pages, and the pages for the preview, while the library is open.
    var linkPreviews: LinkPreviewCenter? { services()?.linkPreviews }

    /// What each link's card shows of its page: the preview loaded, while loading previews is on. Nothing for a link
    /// whose details aren't read yet, or hold only the start of a longer address.
    func linkPreviewer() -> (QuickAccessRow) -> LinkPreview? {
        guard let linkPreviews = services()?.linkPreviews else { return { _ in nil } }
        let details = details
        return { row in
            guard row.kind == .url, let link = details[row.ref]?.wholeLink,
                  case .loaded(let preview) = linkPreviews.state(of: link) else { return nil }
            return preview
        }
    }

    /// Whether the text in images can be recognized and shown here: the library is open.
    var canRecognizeText: Bool { services()?.derivedText != nil }

    /// What the text column shows, while it shows: a job under way, then how the latest job ended, and otherwise what
    /// an earlier one saved.
    var textColumn: TextColumn? {
        guard let column = textColumnContents?.column, let row = selection.selectedRow else { return nil }
        return column.waiting { waitHolding(.extractText, of: row)?.notBefore }
    }

    /// The whole result the text column shows, as it was saved: what Return takes.
    var textColumnResult: DerivedText? {
        guard let result = textColumnContents?.result, result.status == .complete else { return nil }
        return result
    }

    /// What the text column shows, and the saved result behind it when that is what it shows, from what the store kept
    /// of the image once it has said.
    private var textColumnContents: ResultColumnContents.Contents<TextColumn>? {
        guard let ref = textColumnRef, let derivedText = services()?.derivedText else { return nil }
        return ResultColumnContents.text(for: ref, in: derivedText, kept: keptText)
    }

    /// Whether the column shows how the latest recognition of its image just ended: the text it made, that it found
    /// none, or why it failed, rather than text kept from before or brought back by stopping a recognition.
    var isTextColumnJustMade: Bool { textColumnEnding != nil }

    /// The latest recognition's ending that the column shows, which tells one ending from another so that each is
    /// said once; nil while the column shows something else.
    var textColumnEnding: UUID? {
        guard let ref = textColumnRef, let derivedText = services()?.derivedText else { return nil }
        return derivedText.latestEnding(for: ref, operation: .extractText)
    }

    /// Opens the preview with the text in the selected image beside it, and recognizes the text unless something was
    /// made of it already; a failure is tried again. Asked for while the column says a recognition failed, or found no
    /// text, it tries again. The recognition starts whatever the selection does next. Nothing happens for a clip that
    /// isn't an image.
    func showTextInImage() {
        guard let row = selection.selectedRow, row.kind == .image, services()?.derivedText != nil else { return }
        if textColumnRef == row.ref, textColumn?.offersTryAgain == true {
            extractText()
            return
        }
        openResultColumn(.text)
        let engine = chosenEngine(for: .extractText, of: row.ref)
        askForThePerson(row.ref, .extractText) {
            $0.extractTextUnlessMade(from: row.ref, keepingLineBreaks: keepsLineBreaks, using: engine)
        }
    }

    func closeResultColumn() {
        resultColumn = nil
    }

    /// Makes what the open column shows again on this Mac, as it was asked for: what a person asks for where a cloud
    /// model couldn't make it. The clip's requests of the kind are made here until the panel opens again, as With
    /// makes them; Settings still chooses where other clips' go.
    func useOnThisMac() {
        switch resultColumn {
        case .text?: extractText(with: .onThisMac)
        case .translation?: translate(with: .onThisMac)
        case nil: break
        }
    }

    /// The system's request to download the languages a translation on this Mac needs, while it asks. The band runs
    /// it, so the system asks in a sheet over the panel, which stays open until the sheet is answered. A panel closed
    /// all the same, as by Close All, keeps the request and shows again with the sheet; an answer then ends it, and a
    /// closed panel reads and translates nothing.
    private(set) var languageDownload: LanguageDownload?
    /// The clip whose translation asked for `languageDownload`.
    @ObservationIgnored private var languageDownloadRef: ContentRef?
    /// Reads what the pair needs once the person has answered, and translates again where it is downloaded.
    @ObservationIgnored private(set) var checkingDownloadedPair: Task<Void, Never>?

    /// Asks the system to download `pair`'s languages, as the translation column's Download… does. A request still
    /// under way gives way to it.
    func downloadLanguages(_ pair: TranslationPair) {
        guard let ref = translationColumnRef, let derivedText = services()?.derivedText else { return }
        languageDownloadRef = ref
        languageDownload = derivedText.languageDownload(pair, after: languageDownload)
    }

    /// The person answered the system about `download`'s languages: the language menu's marks are read again, and
    /// where the pair is downloaded now and the column still says the same clip's translation needs it, the clip is
    /// translated again, as Try Again does, which is what the languages were downloaded for. The system says nothing of
    /// whether they were, and languages still downloading in the background aren't downloaded yet: Try Again
    /// translates once they are. A panel closed meanwhile reads nothing: it reads the marks again as it opens.
    func languageDownloadEnded(_ download: LanguageDownload) {
        guard download === languageDownload else { return }
        languageDownload = nil
        let ref = languageDownloadRef
        languageDownloadRef = nil
        guard isOpen, let derivedText = services()?.derivedText else { return }
        translationLanguages.showAgain(in: derivedText)
        readTranslationLanguages()
        checkingDownloadedPair?.cancel()
        checkingDownloadedPair = Task { [weak self] in
            let status = await derivedText.status(of: download.pair)
            guard !Task.isCancelled, let self, status == .installed, let ref, translationColumnRef == ref,
                  translationColumn?.languagesToDownload == download.pair else { return }
            translate()
        }
    }

    /// Where the text column's text is made, or was: what made what the store kept, where that is what it shows; else
    /// what makes, or made, what it shows, as the library knows it; and while it shows nothing made, as while it offers
    /// to extract the text, the engine Settings chose for the task.
    var textColumnEngine: ColumnEngine {
        columnEngine(for: textColumnRef, operation: .extractText, keptBy: textColumnContents?.keptBy)
    }

    /// Where the translation column's translation is made, or was, as the text column's text is; while the text in
    /// an image is read first, where it is read.
    var translationColumnEngine: ColumnEngine {
        let contents = translationColumnContents
        if contents?.column.isRecognizingText == true {
            return columnEngine(for: translationColumnRef, operation: .extractText, keptBy: nil)
        }
        return columnEngine(for: translationColumnRef, operation: .translate, keptBy: contents?.keptBy)
    }

    /// What the result the text column shows took, as its model counted it, and about what that cost: nil while it
    /// shows no saved result, or one whose engine counted nothing, as this Mac's.
    var textColumnUsage: String? { UsageWords.describe(textColumnContents?.result) }

    /// What the translation the column shows took, and about what that cost, as for the text column.
    var translationColumnUsage: String? { UsageWords.describe(translationColumnContents?.result) }

    /// What VoiceOver calls the translation column by: where its translation is made, or was, or is to be. While the
    /// text in an image is read first, the engine that is to translate it, where the subtitle names the one reading it.
    var translationColumnTitleEngine: ColumnEngine {
        guard translationColumn?.isRecognizingText == true, let ref = translationColumnRef,
              let name = services()?.derivedText?.translatorName(waitingFor: ref) else { return translationColumnEngine }
        return ColumnEngine(named: name)
    }

    private func columnEngine(for ref: ContentRef?, operation: DerivedTextOperation, keptBy: String?) -> ColumnEngine {
        if let keptBy { return ColumnEngine(named: keptBy) }
        if let ref, let name = services()?.derivedText?.engineName(for: ref, operation: operation) {
            return ColumnEngine(named: name)
        }
        switch engine(for: operation, of: ref) {
        case .success(let engine?)?: return .cloud((engine as? any SendingEngine)?.model.displayName)
        case .failure?: return .cloud(nil)
        case .success(nil)?, nil: return .onThisMac
        }
    }

    /// The engine a person's request for `ref`'s `operation` goes to, made as they ask: nil for this Mac's, or one that
    /// says why the request can't go.
    private func chosenEngine(for operation: DerivedTextOperation, of ref: ContentRef) -> (any ChosenEngine)? {
        switch engine(for: operation, of: ref) {
        case .success(let engine)?: engine
        case .failure(let reason)?: RefusedEngine(reason: reason)
        case nil: nil
        }
    }

    /// The engine `ref`'s requests for `operation` go to: the one a person chose for it, else the one Settings chose
    /// for the task; nil for this Mac's. Or why they can't go; nil where nothing says, as this Mac's.
    private func engine(for operation: DerivedTextOperation,
                        of ref: ContentRef?) -> Result<(any ChosenEngine)?, GenerationError>? {
        switch ref.flatMap({ choice(for: operation, of: $0) }) {
        case .onThisMac?: .success(nil)
        case .cloud(let provider)?: services()?.providerEngine?(operation, provider).map { $0 }
        case nil: services()?.requestEngine?(operation)
        }
    }

    /// The engine that reads the text in the image `ref` for its translation, where it isn't known: this Mac's where
    /// this Mac was chosen to translate it, else the one its text is made with.
    private func readingEngine(of ref: ContentRef) -> (any ChosenEngine)? {
        choice(for: .translate, of: ref) == .onThisMac ? nil : chosenEngine(for: .extractText, of: ref)
    }

    // MARK: Choosing an engine for one clip

    /// The engines a With menu offers for `operation`: this Mac's, then each cloud model a person may choose; none
    /// where requests go nowhere else.
    func engineOptions(for operation: DerivedTextOperation) -> [RequestEngineOption] {
        services()?.engineChoices?(operation) ?? []
    }

    /// Whether a person may choose the engine for `operation`: cloud models are offered beside this Mac.
    func offersEngineChoice(for operation: DerivedTextOperation) -> Bool {
        if let offers = services()?.offersEngineChoice { return offers(operation) }
        return engineOptions(for: operation).count > 1
    }

    /// The engine `ref`'s requests for `operation` go to, which its With menu checks: the one chosen for it, else the
    /// one Settings chose for the task. Nil where no With menu is offered.
    func currentEngine(for operation: DerivedTextOperation, of ref: ContentRef?) -> EngineChoice? {
        let settings = engineOptions(for: operation).first(where: \.isDefault)?.choice
        return ref.flatMap { choice(for: operation, of: $0) } ?? settings
    }

    /// Where a request for `row`'s `operation` goes, as the item that makes it says: the cloud model that makes it, and
    /// for the translation of an image whose text isn't known yet, first the one that reads it, as
    /// `RequestDestination(_:maker:reader:translatesHere:)` sets out.
    func requestDestination(for operation: DerivedTextOperation, of row: QuickAccessRow?) -> RequestDestination {
        let readsImage = operation == .translate && row.map { $0.kind == .image && readsFirst($0.ref) } == true
        return RequestDestination(operation, maker: currentOption(for: operation, of: row?.ref),
                                  reader: readsImage ? currentOption(for: .extractText, of: row?.ref) : nil,
                                  translatesHere: row.map { choice(for: .translate, of: $0.ref) == .onThisMac } == true)
    }

    /// The engine `ref`'s requests for `operation` go to, as its With menu offers it, or names one it offers no more.
    private func currentOption(for operation: DerivedTextOperation, of ref: ContentRef?) -> RequestEngineOption? {
        RequestEngineOption.offered(currentEngine(for: operation, of: ref), among: engineOptions(for: operation)) {
            if case .failure(let error)? = services()?.providerEngine?(operation, $0) { error.message } else { nil }
        }
    }

    /// Whether translating the image `ref` reads it first: its text isn't known in this session, nor kept from before,
    /// as far as its card knows.
    private func readsFirst(_ ref: ContentRef) -> Bool {
        services()?.derivedText?.needsReading(ref) == true && keptResults[.extractText]?[ref] == nil
    }

    /// The engine a person chose for `ref`'s requests for `operation`, where they chose one since the panel opened.
    private func choice(for operation: DerivedTextOperation, of ref: ContentRef) -> EngineChoice? {
        chosenEngines[operation]?[ref]
    }

    /// Makes the text in the selected image with `choice`, as Extract Text With chose it: in the column, opened where
    /// it isn't, again where it was made before. The image's text is made there until the panel opens again, as Try
    /// Again makes it. Nothing happens for a clip that isn't an image.
    func extractText(with choice: EngineChoice) {
        guard let row = selection.selectedRow, row.kind == .image, services()?.derivedText != nil else { return }
        chosenEngines[.extractText, default: [:]][row.ref] = choice
        openResultColumn(.text)
        extractText()
    }

    /// Translates the selected text, or the text in the selected image, with `choice`, as Translate With chose it: in
    /// the column, opened where it isn't, again where it was translated before, into the language Try Again would
    /// translate it into: that of the latest request, else the one Translate would translate it into. The clip is
    /// translated there until the panel opens again, as Try Again and another language translate it. Nothing happens
    /// for a clip that can't be translated.
    func translate(with choice: EngineChoice) {
        guard let row = selection.selectedRow, Self.isTranslatable(row.kind),
              let derivedText = services()?.derivedText else { return }
        chosenEngines[.translate, default: [:]][row.ref] = choice
        // Told before the column opens, as `tooSoon(_:choosing:)` tells it, whatever the column reads meanwhile.
        let target = requestedTarget(nil, for: row, derivedText)
        if translationColumnRef != row.ref { openResultColumn(.translation) }
        translate(into: target)
    }

    /// Shows `column` beside the preview, opening the preview where it is closed.
    private func openResultColumn(_ column: ResultColumn) {
        resultColumn = column
        if !isPreviewExpanded {
            isPreviewExpanded = true
            loadPreview()
        }
    }

    // MARK: Asking before sending

    /// The question the result column shows before a request of the person's goes to a cloud model. None shows while
    /// a command waits on the review card, which lies in the preview's place.
    var shownQuestion: SendQuestion? {
        guard commandReview == nil else { return nil }
        switch resultColumn {
        case .text?: if case .asking(let question)? = textColumn { return question }
        case .translation?: if case .asking(let question)? = translationColumn { return question }
        case nil: break
        }
        return nil
    }

    /// The item and operation the question shown is about.
    var shownQuestionSubject: (ref: ContentRef, operation: DerivedTextOperation)? {
        guard shownQuestion != nil else { return nil }
        switch resultColumn {
        case .text?: return textColumnRef.map { ($0, .extractText) }
        case .translation?: return translationColumnRef.map { ($0, .translate) }
        case nil: return nil
        }
    }

    /// Whether sending the question shown keeps the answer, as its "Don't ask again" says.
    var keepsAnswer: Bool {
        guard let asked = shownQuestionSubject else { return false }
        return services()?.derivedText?.keepsAnswer(for: asked.ref, operation: asked.operation) ?? false
    }

    /// Turns the shown question's "Don't ask again" on or off.
    func setKeepsAnswer(_ keeps: Bool) {
        guard let asked = shownQuestionSubject else { return }
        services()?.derivedText?.setKeepsAnswer(keeps, for: asked.ref, operation: asked.operation)
    }

    /// Answers the question the result column shows: sends the request, keeping the answer when "Don't ask again" is
    /// on, or cancels it.
    func answerQuestion(send: Bool) {
        guard let asked = shownQuestionSubject, let derivedText = services()?.derivedText else { return }
        derivedText.answer(for: asked.ref, operation: asked.operation, send: send)
    }

    /// Answers as the question's default button does: Send, or Don't Send for text that looks like it holds a
    /// credential.
    func answerQuestionByDefault() {
        answerQuestion(send: shownQuestion?.sendIsDefault == true)
    }

    /// Recognizes the text in the image the column shows, again if it was made before: with the engine chosen for the
    /// image, or else the one Settings chose for the task.
    func extractText() {
        guard let ref = textColumnRef else { return }
        let engine = chosenEngine(for: .extractText, of: ref)
        askForThePerson(ref, .extractText) {
            $0.extractText(from: ref, keepingLineBreaks: keepsLineBreaks, using: engine)
        }
    }

    /// Whether there is a recognition to stop in the column: one under way or waiting its turn, or one asked for that
    /// waits on what the store kept.
    var canStopTextRecognition: Bool {
        guard let ref = textColumnRef, let derivedText = services()?.derivedText else { return false }
        return textColumn?.isRecognizing == true || derivedText.isWaitingToStart(ref, operation: .extractText)
    }

    func stopTextRecognition() {
        guard let ref = textColumnRef else { return }
        services()?.derivedText?.stop(ref, operation: .extractText)
    }

    // MARK: Translation

    /// Whether the selected clip is a text, or an image, whose translation the preview can show beside it.
    var offersTranslation: Bool {
        guard let kind = selection.selectedRow?.kind else { return false }
        return Self.isTranslatable(kind) && services()?.derivedText != nil
    }

    /// Whether a clip of this kind can be translated: a text, or the text in an image.
    static func isTranslatable(_ kind: ContentKind) -> Bool { kind == .text || kind == .image }

    /// The language translations are made in: the one fixed in Settings, else the one last chosen from the language
    /// menu, while Translation offers it, or else the first the person prefers that it offers, each in the region the
    /// person wants it in.
    var translationTarget: Locale.Language {
        translationLanguages.target(fixed: fixedTranslationTarget, lastUsed: chosenTranslationTarget)
    }

    /// The language to offer where the text is in the one asked for already; nil without another.
    func translationTarget(after language: Locale.Language) -> Locale.Language? {
        translationLanguages.target(after: language)
    }

    /// The language menu for the selected clip.
    var translationLanguageMenu: TranslationLanguageMenu {
        translationLanguageMenu(for: selection.selectedRow?.ref)
    }

    /// The language menu for a clip: the languages the person prefers that translations can be made in, then English,
    /// then the others by name, each once whatever its regions, in the region translations into it are made in. Once
    /// the clip's text was told to be in a language in this showing, each is marked for what translating from that
    /// language into it needs. Until Translation's languages are read, the person's own and English. The language the
    /// clip's column shows, or else the one translations are made in, is chosen.
    func translationLanguageMenu(for ref: ContentRef?) -> TranslationLanguageMenu {
        let shown = ref != nil && ref == translationColumnRef ? translationColumn?.language : nil
        let chosen = shown.map(Locale.Language.init(identifier:)) ?? translationTarget
        return translationLanguages.menu(for: ref, chosen: chosen)
    }

    /// Tells the selected clip's language from the text quick access has of it, unless that was done in this showing,
    /// and reads what translating from that language needs, unless that was read: what the language menu marks.
    /// Without text at hand, as before a text's preview is read or while an image's text is unknown, it does nothing
    /// yet; the panel asks again as it updates.
    func readTranslationLanguages() {
        guard let row = selection.selectedRow, Self.isTranslatable(row.kind),
              let derivedText = services()?.derivedText else { return }
        translationLanguages.readMarks(for: row.ref, text: { textAtHand(for: row, derivedText) }, in: derivedText)
    }

    /// The text a clip's language is told from, as quick access already has it: a text's preview, or an image's text,
    /// recognized in this session or kept from before. Nil until it is at hand: a clip is never read again for it.
    private func textAtHand(for row: QuickAccessRow, _ derivedText: DerivedTextCoordinator) -> String? {
        if row.kind == .image {
            if let recognized = derivedText.recognizedText(in: row.ref) { return recognized }
            // An image kept as having no text has none to tell its language from yet.
            guard keptText?.isRead(for: row.ref) == true, let kept = keptText?.result?.text, !kept.isEmpty else {
                return nil
            }
            return kept
        }
        guard previewedRef == row.ref, case .text(let text, _) = TranslationOriginal(preview) else { return nil }
        return text
    }

    /// Chooses a language from the language menu, by its code: the last used one, which translations are made in
    /// unless Settings fixes one. The selected clip's translation shows beside it, made in that language, in the
    /// region the person wants it in, unless the column shows a whole one in it or one is being made in it. Returns
    /// the code, without a region, for the panel to keep; a code that names no language chooses nothing and returns
    /// nil.
    @discardableResult
    func chooseTranslationLanguage(_ code: String) -> String? {
        guard let code = TranslationTargets.code(of: code) else { return nil }
        chosenTranslationTarget = code
        let language = translationLanguages.variant(of: Locale.Language(identifier: code))
        guard let row = selection.selectedRow, Self.isTranslatable(row.kind),
              let derivedText = services()?.derivedText else { return code }
        openResultColumn(.translation)
        readTranslationLanguages()
        if showsTranslation(of: row, into: language, derivedText) { return code }
        // The language the provider turned away for too many requests isn't sent to it again before the time it said:
        // the library sends nothing, and the column shows why and how long is left.
        let translator = chosenEngine(for: .translate, of: row.ref)
        let reader = row.kind == .image ? readingEngine(of: row.ref) : nil
        askForThePerson(row.ref, .translate) {
            if row.kind == .image {
                $0.translateText(inImage: row.ref, to: language, keepingLineBreaks: keepsLineBreaks,
                                 recognizingWith: reader, translatingWith: translator)
            } else {
                $0.translate(row.ref, to: language, using: translator)
            }
        }
        return code
    }

    /// The person's choice of language, as the panel opens: the one fixed in Settings, else the one last chosen in
    /// the language menu. Without either, or with codes that name no language, translations are made in the first
    /// language the person prefers. It changes nothing shown.
    func restoreTranslationTarget(_ code: String?, fixed: String?) {
        chosenTranslationTarget = code.flatMap(TranslationTargets.code(of:))
        fixedTranslationTarget = fixed.flatMap(TranslationTargets.code(of:))
    }

    /// What the translation column shows, while it shows: a job under way, then how the latest job ended, and
    /// otherwise what an earlier one saved.
    var translationColumn: TranslationColumn? {
        guard let column = translationColumnContents?.column, let row = selection.selectedRow else { return nil }
        return column.waiting { waitHolding(.translate, of: row)?.notBefore }
    }

    /// The whole translation the column shows, as it was saved: what Return takes.
    var translationColumnResult: DerivedText? {
        guard let result = translationColumnContents?.result, result.status == .complete else { return nil }
        return result
    }

    /// The text the translation is of, as the preview shows it, for the column beside the translation. An image's text
    /// is translated beside the image itself, while its preview loads too.
    var translationOriginal: TranslationOriginal {
        selection.selectedRow?.kind == .image ? .image : TranslationOriginal(preview)
    }

    /// What the translation column shows, and the saved result behind it when that is what it shows, from what the
    /// store kept of the clip once it has said.
    private var translationColumnContents: ResultColumnContents.Contents<TranslationColumn>? {
        guard let ref = translationColumnRef, let derivedText = services()?.derivedText else { return nil }
        return ResultColumnContents.translation(for: ref, isImage: selection.selectedRow?.kind == .image,
                                                in: derivedText, kept: keptTranslation)
    }

    /// The latest translation's ending that the column shows, which tells one ending from another so that each is
    /// said once; nil while the column shows something else.
    var translationColumnEnding: UUID? {
        guard let ref = translationColumnRef, let derivedText = services()?.derivedText else { return nil }
        return derivedText.latestEnding(for: ref, operation: .translate)
    }

    /// Whether the column shows how the latest translation of its clip just ended.
    var isTranslationColumnJustMade: Bool { translationColumnEnding != nil }

    /// Opens the preview with the translation of the selected text, or of the text in the selected image, beside it,
    /// and translates unless something was made of it already, recognizing an image's text first where none is known;
    /// a failure is tried again. Asked for while the column says a translation failed, it tries again. Nothing happens
    /// for a clip that can't be translated.
    func showTranslation() {
        guard let row = selection.selectedRow, Self.isTranslatable(row.kind), services()?.derivedText != nil else {
            return
        }
        if translationColumnRef == row.ref, translationColumn?.offersTryAgain == true {
            translate()
            return
        }
        openResultColumn(.translation)
        readTranslationLanguages()
        let translator = chosenEngine(for: .translate, of: row.ref)
        let reader = row.kind == .image ? readingEngine(of: row.ref) : nil
        askForThePerson(row.ref, .translate) {
            if row.kind == .image {
                $0.translateImageUnlessMade(row.ref, to: translationTarget, keepingLineBreaks: keepsLineBreaks,
                                            recognizingWith: reader, translatingWith: translator)
            } else {
                $0.translateUnlessMade(row.ref, to: translationTarget, using: translator)
            }
        }
    }

    /// Translates the text the column shows again: into `language` when given; else, where the text is in the
    /// language asked for already, into the one the column offers next; else into the language that failed or the one
    /// shown, or the one translations are made in. It goes to the engine chosen for the clip, or else the one Settings
    /// chose for the task.
    func translate(into language: Locale.Language? = nil) {
        guard let ref = translationColumnRef, let row = selection.selectedRow,
              let derivedText = services()?.derivedText else { return }
        // A language the column names is kept without its region: it is made in the region the person wants it in.
        let target = requestedTarget(language, for: row, derivedText)
        // The text in an image is translated again as it was recognized, and recognized first only where it never was.
        let isImage = row.kind == .image
        let translator = chosenEngine(for: .translate, of: ref)
        let reader = isImage ? readingEngine(of: ref) : nil
        askForThePerson(ref, .translate) {
            if isImage {
                $0.translateText(inImage: ref, to: target, keepingLineBreaks: keepsLineBreaks,
                                 recognizingWith: reader, translatingWith: translator)
            } else {
                $0.translate(ref, to: target, using: translator)
            }
        }
    }

    /// Whether there is a translation to stop in the column: one under way or waiting its turn, or one asked for that
    /// waits on what the store kept.
    var canStopTranslation: Bool {
        guard let ref = translationColumnRef, let derivedText = services()?.derivedText else { return false }
        return translationColumn?.isTranslating == true || derivedText.isWaitingToStart(ref, operation: .translate)
    }

    func stopTranslation() {
        guard let ref = translationColumnRef else { return }
        services()?.derivedText?.stop(ref, operation: .translate)
    }

    /// The whole text the column shows, made now or kept from before, whether or not the library could keep it: what
    /// copying all of it and Save Text as Snippet take. Part of a text, as a stopped or cut-off one is, can only be
    /// copied by selecting it.
    var textColumnText: String? { textColumn?.wholeText }

    /// Whether the text beside the image, or the translation beside the text, was copied just now.
    var isTextCopied: Bool {
        guard let copied, let column = resultColumn else { return false }
        return copied.ref == resultColumnRef && copied.column == column
    }

    /// The clip the preview shows a result beside: an image with its text, or a text with its translation.
    var resultColumnRef: ContentRef? { textColumnRef ?? translationColumnRef }

    /// The whole result the preview shows beside the clip, whether or not the library could keep it.
    var resultColumnText: String? { textColumnRef != nil ? textColumnText : translationColumnText }

    /// The whole result the preview shows beside the clip, as it was saved: what Return takes.
    var resultColumnResult: DerivedText? { textColumnRef != nil ? textColumnResult : translationColumnResult }

    /// The whole translation the column shows, made now or kept from before, whether or not the library could keep it.
    var translationColumnText: String? { translationColumn?.wholeText }

    /// Copies the text beside an image, or the translation beside a text, or `part` of it as its own Copy hands it
    /// over, as plain text that capture skips. The panel stays open, and says for a moment that it copied. Returns
    /// whether the clipboard was written.
    @discardableResult
    func copyText(_ part: String? = nil) -> Bool {
        guard let ref = resultColumnRef, let column = resultColumn, let text = part ?? resultColumnText,
              let paste = services()?.paste, paste.copyText(text) else { return false }
        copied = (ref, column)
        textCopiedNote?.cancel()
        textCopiedNote = Task { [weak self] in
            try? await Task.sleep(for: Self.textCopiedNoteDuration)
            guard !Task.isCancelled else { return }
            self?.copied = nil
        }
        return true
    }

    /// What Save Text as Snippet came to: no whole text to keep; a message the toolbar now shows; or a save that went
    /// on while the column it was asked for closed or moved on, which says nothing.
    enum TextSaveOutcome: Equatable {
        case nothingToSave, said(String), interrupted
    }

    /// ⌘S while the preview shows the text beside an image: that text becomes a snippet of its own, a new item, and
    /// the image stays as it was. Saved again in this showing, it is there already. What the save came to is said
    /// only while the same image's text shows.
    @discardableResult
    func saveTextAsSnippet() async -> TextSaveOutcome {
        guard isOpen, !saving, let ref = resultColumnRef, let text = resultColumnText, let currentSession = session,
              let library = services()?.library else { return .nothingToSave }
        let name = textColumnRef != nil ? "Text" : "Translation"
        failure = nil
        guard !savedTexts.contains(text) else { return say("Already in Snippets") }
        saving = true
        defer { saving = false }
        func stillAsked() -> Bool { isOpen && session === currentSession && resultColumnRef == ref }
        do {
            let identity = try await library.controller.identity()
            guard stillAsked() else { return .interrupted }
            _ = try await library.create(MemoDraft(body: text), expecting: identity)
            // Saved, whatever the column does meanwhile: saving it again in this showing says so.
            savedTexts.insert(text)
            guard stillAsked() else { return .interrupted }
            // Undo Save takes back a clip saved as a snippet; this is a snippet of its own.
            savedUndo = nil
            canUndoSave = false
            return say("\(name) saved to Snippets")
        } catch {
            guard stillAsked() else { return .interrupted }
            return say("The \(name.lowercased()) couldn't be saved. Try again.")
        }
    }

    private func say(_ message: String) -> TextSaveOutcome {
        saveMessage = message
        return .said(message)
    }

    /// The person's choice of layout, as the panel opens. It changes nothing shown.
    func restoreKeepsLineBreaks(_ keeps: Bool) {
        keepsLineBreaks = keeps
    }

    /// Whether Keep Line Breaks shows as on: as the text in the column is laid out, or without text there, as the
    /// person chose.
    var isKeepLineBreaksOn: Bool {
        textColumn?.keepsLineBreaks ?? keepsLineBreaks
    }

    /// Turns Keep Line Breaks over from what it shows, and recognizes the text shown, or being made, again in that
    /// layout; a recognition asked for that hasn't started yet starts in it. Returns the person's new choice, for the
    /// panel to keep.
    @discardableResult
    func toggleKeepLineBreaks() -> Bool {
        let column = textColumn
        keepsLineBreaks = !(column?.keepsLineBreaks ?? keepsLineBreaks)
        switch column {
        // A recognition asked about goes in the new layout, asked about again.
        case .text?, .unsaved?, .recognizing?, .asking?, .failedAgain(.text, _)?, .failedAgain(.unsaved, _)?:
            extractText()
        case .loading?:
            if let ref = textColumnRef, let derivedText = services()?.derivedText,
               derivedText.isWaitingToStart(ref, operation: .extractText) {
                derivedText.extractTextUnlessMade(from: ref, keepingLineBreaks: keepsLineBreaks,
                                                  using: chosenEngine(for: .extractText, of: ref))
            }
        case .notStarted?:
            // A recognition made in the background for a copy, which the column doesn't show, is taken over in this
            // layout, on this Mac as it was made: laying the text out isn't asking for a cloud model.
            if let ref = textColumnRef, let derivedText = services()?.derivedText,
               derivedText.job(for: ref, operation: .extractText)?.priority == .automatic {
                askForThePerson(ref, .extractText) {
                    $0.extractTextUnlessMade(from: ref, keepingLineBreaks: keepsLineBreaks)
                }
            }
        case .noText?, .failed?, .failedAgain?, nil:
            break
        }
        return keepsLineBreaks
    }

    /// Reads what an earlier job saved of the previewed image's text, for the text column.
    private func readSavedText() {
        readingSavedText?.cancel()
        readingSavedText = nil
        keptText = nil
        guard isPreviewExpanded, let row = selection.selectedRow, row.kind == .image,
              let derivedText = services()?.derivedText else { return }
        let ref = row.ref
        readingSavedText = Task { [weak self] in
            let saved = await derivedText.savedResult(for: ref, operation: .extractText)
            guard !Task.isCancelled, let self, selection.selection == ref else { return }
            keptText = KeptResult(source: ref, result: saved)
            readTranslationLanguages()
            extractWhileViewed(ref, kept: saved)
        }
    }

    /// Reads what an earlier job saved of the previewed clip's translation, for the translation column.
    private func readSavedTranslation() {
        readingSavedTranslation?.cancel()
        readingSavedTranslation = nil
        keptTranslation = nil
        guard isPreviewExpanded, let row = selection.selectedRow, Self.isTranslatable(row.kind),
              let derivedText = services()?.derivedText else { return }
        let ref = row.ref
        readingSavedTranslation = Task { [weak self] in
            let saved = await derivedText.savedResult(for: ref, operation: .translate)
            guard !Task.isCancelled, let self, selection.selection == ref else { return }
            keptTranslation = KeptResult(source: ref, result: saved)
            translateWhileViewed(ref, kept: saved)
        }
    }

    /// With Translate automatically on, the text card the translation column shows is translated in the background
    /// when nothing was kept of it; leaving it stops that.
    private func translateWhileViewed(_ ref: ContentRef, kept: DerivedText?) {
        guard translatesAutomatically, kept == nil, translationColumnRef == ref, selection.selectedRow?.kind == .text,
              let derivedText = services()?.derivedText else { return }
        dropTranslationWhileViewed(keeping: ref)
        // Read again for the card it is already for, as a search's keystrokes read it again, it goes on as it was.
        guard viewedTranslation != ref else { return }
        viewedTranslation = ref
        let delay = viewedTranslationDelay
        let fixed = fixedTranslationTarget
        let lastUsed = chosenTranslationTarget
        viewedTranslationWait = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, viewedTranslation == ref, translationColumnRef == ref else { return }
            derivedText.translateAutomatically(ref, fixed: fixed, lastUsed: lastUsed, whileViewed: true)
        }
    }

    /// Asks for what the person wants of the text or the translation of the card the column shows. That is theirs
    /// while the card shows: what was to be made of it in the background stops, and nothing more is, even once they
    /// stop what they asked for.
    private func askForThePerson(_ ref: ContentRef, _ operation: DerivedTextOperation,
                                 _ ask: (DerivedTextCoordinator) -> Void) {
        guard let derivedText = services()?.derivedText else { return }
        switch operation {
        case .extractText: handTextToThePerson(ref)
        case .translate: handTranslationToThePerson(ref)
        }
        ask(derivedText)
    }

    /// The person asked for the translation of the card the column shows: what was to be made in the background for it
    /// stops, and nothing more is, while it shows.
    private func handTranslationToThePerson(_ ref: ContentRef) {
        dropTranslationWhileViewed(keeping: ref)
        viewedTranslationWait?.cancel()
        viewedTranslationWait = nil
        if viewedTranslation == ref { services()?.derivedText?.stopTranslationWhileViewed(ref) }
        viewedTranslation = ref
    }

    /// Stops what was translated in the background for a card the column no longer shows.
    private func dropTranslationWhileViewed(keeping ref: ContentRef? = nil) {
        guard let viewed = viewedTranslation, viewed != ref else { return }
        viewedTranslation = nil
        viewedTranslationWait?.cancel()
        viewedTranslationWait = nil
        services()?.derivedText?.stopTranslationWhileViewed(viewed)
    }

    /// With Extract text automatically on, the image card the text column shows has its text recognized in the
    /// background when nothing was kept of it, as `translateWhileViewed` translates a text card; leaving it stops that.
    private func extractWhileViewed(_ ref: ContentRef, kept: DerivedText?) {
        guard extractsTextAutomatically, kept == nil, textColumnRef == ref,
              let derivedText = services()?.derivedText else { return }
        dropTextWhileViewed(keeping: ref)
        // Read again for the card it is already for, as a search's keystrokes read it again, it goes on as it was.
        guard viewedText != ref else { return }
        viewedText = ref
        let delay = viewedTextDelay
        viewedTextWait = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, viewedText == ref, textColumnRef == ref else { return }
            // In the layout chosen as it starts.
            derivedText.extractAutomatically(ref, keepingLineBreaks: keepsLineBreaks, whileViewed: true)
        }
    }

    /// The person asked for the text of the image card the column shows, as `handTranslationToThePerson` says of a
    /// translation.
    private func handTextToThePerson(_ ref: ContentRef) {
        dropTextWhileViewed(keeping: ref)
        viewedTextWait?.cancel()
        viewedTextWait = nil
        if viewedText == ref { services()?.derivedText?.stopExtractionWhileViewed(ref) }
        viewedText = ref
    }

    /// Stops what was recognized in the background for an image card the column no longer shows.
    private func dropTextWhileViewed(keeping ref: ContentRef? = nil) {
        guard let viewed = viewedText, viewed != ref else { return }
        viewedText = nil
        viewedTextWait?.cancel()
        viewedTextWait = nil
        services()?.derivedText?.stopExtractionWhileViewed(viewed)
    }

    func togglePreview() {
        isPreviewExpanded.toggle()
        loadPreview()
    }

    var fileAccessStore: FileAccessStore? { services()?.fileAccess }
    var fileAccessIdentity: StoreIdentity? { services()?.fileAccessIdentity }

    /// Explicitly requests source-resolution decoding for the image currently in
    /// the open preview. A failure leaves the fitted preview in place.
    func loadOriginalPreview() {
        guard isPreviewExpanded,
              !isLoadingOriginalPreview,
              case .image = preview,
              let ref = previewedRef,
              let service = services()?.preview else { return }
        let generation = previewGeneration
        isLoadingOriginalPreview = true
        previewMessage = nil
        loadingOriginalPreview?.cancel()
        loadingOriginalPreview = Task {
            defer {
                if self.previewedRef == ref, self.previewGeneration == generation {
                    self.isLoadingOriginalPreview = false
                    self.loadingOriginalPreview = nil
                }
            }
            do {
                guard let loaded = try await service.originalImage(for: ref) else {
                    guard !Task.isCancelled,
                          self.previewedRef == ref,
                          self.previewGeneration == generation,
                          self.isPreviewExpanded else { return }
                    self.previewMessage = "The original image could not be decoded."
                    return
                }
                guard !Task.isCancelled,
                      self.previewedRef == ref,
                      self.previewGeneration == generation,
                      self.selection.selection == ref,
                      self.isPreviewExpanded else { return }
                self.preview = .image(loaded.image, pixelSize: loaded.pixelSize)
            } catch is CancellationError {
                // Selection, closing, or a newer preview owns the result.
            } catch PreviewLoadError.originalImageTooLarge {
                guard !Task.isCancelled,
                      self.previewedRef == ref,
                      self.previewGeneration == generation,
                      self.isPreviewExpanded else { return }
                self.previewMessage = "This image is too large to load at full resolution. The fitted preview remains available."
            } catch {
                guard !Task.isCancelled,
                      self.previewedRef == ref,
                      self.previewGeneration == generation,
                      self.isPreviewExpanded else { return }
                self.previewMessage = "The original image could not be loaded. The fitted preview remains available."
            }
        }
    }

    /// What a key press may act on, captured when the key is pressed.
    struct CopyTarget: Equatable {
        let ref: ContentRef
        let generation: UInt64
        /// The saved text made of the clip that is taken in the clip's place, such as the text recognized in an image.
        var derivedText: DerivedTextPaste? = nil
    }

    /// The selected clip.
    var copyTarget: CopyTarget? {
        selection.executableSelection.map { CopyTarget(ref: $0, generation: selection.generation) }
    }

    /// What Return takes: while the preview shows a result beside the clip, the text in an image or a translation,
    /// that result once it is made whole and kept, and otherwise the selected clip. Nil when there is nothing to take,
    /// as while the result is still being made: then Return takes neither the result nor the clip.
    var actionTarget: CopyTarget? {
        guard let ref = resultColumnRef else { return copyTarget }
        guard selection.executableSelection == ref, let result = resultColumnResult else { return nil }
        return CopyTarget(ref: ref, generation: selection.generation,
                          derivedText: DerivedTextPaste(id: result.id, operation: result.operation,
                                                        textDigest: result.textDigest))
    }

    /// Acts on what was selected when the key was pressed, never a row selected later: writes the clipboard and, for
    /// a paste whose checks pass, sends ⌘V once the panel hides. A command that needs a review writes nothing; it
    /// opens the review instead. `confirmation` is the review's, once the user confirms it.
    func act(on target: CopyTarget, mode: PasteMode, delivery requested: PasteDelivery,
             confirmation: CommandConfirmation? = nil) async {
        guard let session, copying !== session, let paste = services()?.paste else { return }
        // A showing that opened offering Copy only copies, whatever is asked for (decision 2).
        let delivery = preferredDelivery == .paste ? requested : .copy
        copying = session
        defer { if copying === session { copying = nil } }
        failure = nil
        if confirmation == nil, await beginTemplateUse(on: target, delivery: delivery) { return }
        let outcome = await paste.execute(PasteRequest(ref: target.ref, queryGeneration: target.generation, mode: mode,
                                                       session: session, delivery: delivery, dismiss: dismissForPaste,
                                                       returnIsDown: returnIsDown, confirmation: confirmation,
                                                       derivedText: target.derivedText))
        // A reopened panel or a newer selection owns the screen now.
        guard isOpen, self.session === session else { return }
        switch outcome {
        case .copied: complete(.copied)
        case .copiedInstead(let fallback): complete(.copiedInstead(fallback))
        case .dispatched: complete(.dispatched)
        case .needsConfirmation(let review):
            // A review is for the selected row: one that comes back after the selection moved on is not shown.
            guard selection.selection == target.ref else { return }
            reviewedAction = (target, mode, delivery)
            commandReview = review
            onCommandReviewChanged?()
        case .refused(let refusal):
            if selection.selection == target.ref { failure = refusal }
        }
    }

    /// Opens a prompt template's native fill form instead of writing its source. Returns false for every other item.
    private func beginTemplateUse(on target: CopyTarget, delivery: PasteDelivery) async -> Bool {
        guard target.derivedText == nil, target.ref.facet == .memo,
              let session, let services = services() else { return false }
        let library = services.library ?? LibraryService(controller: services.repository.controller)
        func isCurrent() -> Bool { isOpen && self.session === session && copyTarget == target }
        let identity: StoreIdentity
        do {
            identity = try await library.controller.identity()
            guard try await library.readTemplate(target.ref, expecting: identity) != nil else { return false }
        } catch is PromptTemplateDiagnostics {
            if isCurrent() { saveMessage = "Fix the template fields in the snippet editor before using this template." }
            return true
        } catch {
            if isCurrent() { failure = .contentUnavailable }
            return true
        }
        guard isCurrent() else { return true }
        let coordinator = TemplateUseCoordinator(library: library, paste: services.paste)
        await coordinator.begin(
            ref: target.ref, expecting: identity, session: session, delivery: delivery,
            expectedGeneration: target.generation, returnIsDown: returnIsDown, dismiss: dismissForPaste
        ) { [weak self] outcome in
            guard let self, let outcome, isOpen, self.session === session else { return }
            switch outcome {
            case .copied: complete(.copied)
            case .copiedInstead(let fallback): complete(.copiedInstead(fallback))
            case .dispatched: complete(.dispatched)
            case .refused(let refusal): failure = refusal
            case .needsConfirmation: break
            }
        }
        switch coordinator.phase {
        case .filling, .confirming, .failed:
            if isCurrent() { onShowPromptTemplate?(coordinator) }
        default:
            break
        }
        return true
    }

    /// Sends the reviewed action again, with the review's confirmation. The paste service checks the clip, the
    /// target and the delivery again, so any change comes back as a new review.
    func confirmCommand() async {
        guard let commandReview, let reviewedAction else { return }
        await act(on: reviewedAction.target, mode: reviewedAction.mode, delivery: reviewedAction.delivery,
                  confirmation: commandReview.confirmation)
    }

    func cancelCommandReview() {
        dropCommandReview()
    }

    /// Enable Direct Paste…: asks for access, and opens Accessibility settings when the system no longer asks. The
    /// panel checks availability again when it next opens.
    func requestDirectPasteAccess() {
        services()?.paste.requestDirectPasteAccess()
    }

    /// Whether Keeptide can paste directly now, for Settings to say; nil without a library.
    func directPasteAccessState() -> DirectPasteAccessState? {
        services()?.paste.accessState()
    }

    /// How System Settings lets the paste service send ⌘V on this Mac; nil without a library.
    var directPasteSetup: DirectPasteSetup? {
        services()?.paste.setup
    }

    /// Copies what was selected when the key was pressed, never a row selected later.
    func copy(_ target: CopyTarget, mode: PasteMode) async {
        await act(on: target, mode: mode, delivery: .copy)
    }

    func copySelection(_ mode: PasteMode) async {
        guard let target = copyTarget else { return }
        await copy(target, mode: mode)
    }

    var pasteQueue: PasteQueueSession? { services()?.pasteQueue }

    /// Adds the row selected when the command was chosen. The store is read for the memo metadata that a search row
    /// cannot safely authorize, and no content is copied or pasted by this operation.
    func enqueueSelection(_ target: CopyTarget, requestGeneration: UInt64) async {
        guard isOpen, copyTarget == target, let row = selection.rows.first(where: { $0.ref == target.ref }),
              let services = services(), let queue = services.pasteQueue, queue.acceptsRequest(generation: requestGeneration)
        else { return }
        do {
            let identity = try await services.repository.controller.identity()
            guard identity == queue.storeIdentity, isOpen, copyTarget == target else { return }
            var subtitle = row.snippet?.text
            var memoKind: MemoKind?
            var memoFingerprint: Data?
            if target.ref.facet == .memo {
                guard let snapshot = try await services.library?.editingSnapshot(target.ref) else {
                    saveMessage = "This snippet is no longer available."
                    return
                }
                subtitle = snapshot.body ?? subtitle
                memoKind = snapshot.kind
                memoFingerprint = snapshot.memoFingerprint
            }
            guard isOpen, copyTarget == target, queue.acceptsRequest(generation: requestGeneration) else { return }
            queue.enqueue(PasteQueueEntry(storeIdentity: identity, ref: target.ref, expectedKind: row.kind,
                                           expectedMemoKind: memoKind, memoFingerprint: memoFingerprint,
                                           displayTitle: row.title, displaySubtitle: subtitle,
                                           source: .manual))
            saveMessage = WorkflowText.value("Added to Paste Queue", "已加入粘贴队列")
        } catch {
            guard isOpen, copyTarget == target, queue.acceptsRequest(generation: requestGeneration) else { return }
            saveMessage = "This item could not be added to the Paste Queue."
        }
    }

    /// Saves the captured selection without changing or duplicating its immutable payload.
    /// Every await is fenced by the panel session and captured selection. A clip whose content is not all there, such
    /// as a file reference that has to be found again, is not saved, and the message says why.
    func saveSelection(_ target: CopyTarget) async {
        await save(target, placing: nil)
    }

    /// ⇧⌘M: the selected clip saved straight into `collection` in one transaction, or the snippet it was saved as
    /// added to it. A snippet's card knows its collections: choosing one it is in takes it out, and any other adds it.
    /// Adding one that is in it already writes nothing.
    func saveSelection(_ target: CopyTarget, into collection: CollectionSummary) async {
        await save(target, placing: .collection(collection))
    }

    /// ⌘D: a snippet's favorite mark turns over. A clip is saved as a favorite snippet, or the snippet it was saved as
    /// becomes a favorite: the card does not know whether it is one already, so ⌘D never takes the mark away there.
    func toggleFavoriteSelection(_ target: CopyTarget) async {
        await save(target, placing: .favorite)
    }

    private enum Placement: Equatable {
        case collection(CollectionSummary)
        case favorite
    }

    private func save(_ target: CopyTarget, placing placement: Placement?) async {
        guard isOpen, !saving, copyTarget == target, let currentSession = session,
              let services = services(), let library = services.library else { return }
        saving = true
        defer { saving = false }
        // The save is what was done last: a refused copy's reason before it no longer answers it.
        failure = nil
        func stillAsked() -> Bool { isOpen && session === currentSession && copyTarget == target }
        // A snippet's card knows its favorite mark and its collections as the key was pressed.
        let card = selection.rows.first { $0.ref == target.ref }
        let cardIsFavorite = card?.isFavorite ?? false
        let cardCollections = Set(card?.collectionIDs ?? [])
        do {
            let identity = try await library.controller.identity()
            guard stillAsked() else { return }
            // A snippet is placed or marked as it is; only a clip is saved first.
            if target.ref.facet == .memo {
                guard let placement, let changes = services.collectionChanges else {
                    saveMessage = "Already in Snippets"
                    return
                }
                try await place([target.ref], placement, by: changes, onSnippet: true, wasFavorite: cardIsFavorite,
                                wasIn: cardCollections, identity: identity, stillAsked: stillAsked)
                return
            }
            let content = try await services.repository.read(target.ref)
            guard stillAsked() else { return }
            guard content.integrity == .complete else {
                savedUndo = nil
                canUndoSave = false
                saveMessage = "This clip can't be saved as a snippet until its content is available."
                return
            }
            var collection: CollectionSummary?
            if case .collection(let chosen)? = placement { collection = chosen }
            let favorite = placement == .favorite
            let outcome = try await library.saveAsMemo(target.ref.itemID,
                                                       collectionIDs: collection.map { [$0.id] } ?? [],
                                                       isFavorite: favorite, expecting: identity)
            guard stillAsked() else { return }
            switch outcome {
            case .created(let ref):
                let snapshot = try await library.editingSnapshot(ref)
                guard stillAsked() else { return }
                savedUndo = (target.ref, target.ref.itemID, snapshot.memoID, snapshot.memoFingerprint, identity)
                canUndoSave = true
                saveMessage = favorite ? "Saved as Snippet · Added to Favorites"
                    : collection.map { "Saved to “\($0.name)”" } ?? "Saved to Snippets"
                updateRow(ref: target.ref) {
                    $0.savedAsMemo = true
                    if favorite { $0.isFavorite = true }
                }
            case .existing(let memoRef):
                // ⌘S again lets an earlier save's undo go; placing the snippet keeps it.
                guard let placement, let changes = services.collectionChanges else {
                    savedUndo = nil
                    canUndoSave = false
                    saveMessage = "Already in Snippets"
                    return
                }
                try await place([memoRef], placement, by: changes, onSnippet: false, wasFavorite: false,
                                wasIn: [], identity: identity, stillAsked: stillAsked)
                if placement == .favorite, stillAsked() { updateRow(ref: target.ref) { $0.isFavorite = true } }
            }
        } catch {
            guard stillAsked() else { return }
            var gone = false
            if case .collection(let collection)? = placement { gone = await isGone(collection, in: services) }
            guard stillAsked() else { return }
            if gone {
                explainCollectionGone()
            } else {
                saveMessage = "This item could not be saved. Try again."
            }
        }
    }

    /// Places or marks snippets that exist already, and says what came of it: on a snippet's own card as it is, on a
    /// clip's card after "Already in Snippets". `wasIn` holds the collections the card showed the snippet in.
    private func place(_ refs: [ContentRef], _ placement: Placement, by changes: any QuickAccessCollectionChanges,
                       onSnippet: Bool, wasFavorite: Bool, wasIn: Set<CollectionID>, identity: StoreIdentity,
                       stillAsked: () -> Bool) async throws {
        let prefix = onSnippet ? "" : "Already in Snippets · "
        switch placement {
        case .collection(let collection):
            let place = "“\(collection.name)”"
            // A snippet's card knows its collections, and choosing one it is in takes it out; a clip's only adds.
            if onSnippet, wasIn.contains(collection.id) {
                _ = try await changes.removeSnippets(refs, from: collection.id, expecting: identity)
                guard stillAsked() else { return }
                for ref in refs { updateRow(ref: ref) { $0.collectionIDs.removeAll { $0 == collection.id } } }
                leftCollections[collection.id, default: []].formUnion(refs.map(HiddenFacet.init))
                // In that collection's own list its card leaves with it, as the library's row does.
                if list == .collection(collection.id) {
                    for ref in refs {
                        if let removed = selection.removeRows(of: ref) { rowsWereTakenOff(removed) }
                    }
                }
                saveMessage = "Removed from \(place)"
                return
            }
            let added = try await changes.addSnippets(refs, to: collection.id, expecting: identity)
            leftCollections[collection.id]?.subtract(refs.map(HiddenFacet.init))
            guard stillAsked() else { return }
            saveMessage = added ? "\(prefix)Added to \(place)" : "Already in \(place)"
            if onSnippet {
                let order = collections.map(\.id)
                for ref in refs {
                    updateRow(ref: ref) { row in
                        if !row.collectionIDs.contains(collection.id) {
                            row.collectionIDs = CollectionBadge.ordered(row.collectionIDs + [collection.id], by: order)
                        }
                    }
                }
            }
        case .favorite:
            // A snippet's card knows its mark and turns it over; a clip's only adds it.
            let favorite = onSnippet ? !wasFavorite : true
            try await changes.markSnippets(refs, favorite: favorite, expecting: identity)
            guard stillAsked() else { return }
            saveMessage = "\(prefix)\(favorite ? "Added to" : "Removed from") Favorites"
            if onSnippet { for ref in refs { updateRow(ref: ref) { $0.isFavorite = favorite } } }
        }
    }

    /// ⇧⌘M with no collection to choose: the toolbar says what it takes.
    func explainNoCollections() {
        failure = nil
        saveMessage = ActionMenu.noCollectionsHelp
    }

    /// A collection chosen from a menu that went while the menu was open: the toolbar says so, and the collections are
    /// read again.
    func explainCollectionGone() {
        failure = nil
        saveMessage = "This collection no longer exists."
        collectionsDidChange()
    }

    /// Whether `collection` is no longer among the collections, read again; a read that fails says nothing.
    private func isGone(_ collection: CollectionSummary, in services: QuickAccessServices) async -> Bool {
        guard let reader = services.collections, let read = try? await reader.collections() else { return false }
        return !read.contains { $0.id == collection.id }
    }

    func undoSaveSelection() async {
        guard isOpen, !saving, let savedUndo, let currentSession = session,
              let library = services()?.library else { return }
        saving = true
        defer { saving = false }
        failure = nil
        do {
            try await library.undoSaveAsMemo(
                savedUndo.itemID,
                memoID: savedUndo.memoID,
                expectedFingerprint: savedUndo.fingerprint,
                expecting: savedUndo.identity
            )
            guard isOpen, session === currentSession else { return }
            self.savedUndo = nil
            canUndoSave = false
            saveMessage = "Save undone"
            updateRow(ref: savedUndo.ref) { $0.savedAsMemo = false }
        } catch {
            guard isOpen, session === currentSession else { return }
            saveMessage = "This snippet changed and cannot be undone safely."
        }
    }

    // MARK: Recently Deleted

    /// Whether the selected row can go to Recently Deleted: there is a library to move it in, and it can be acted on.
    var canMoveToRecentlyDeleted: Bool { services()?.lifecycle != nil && selection.executableSelection != nil }

    /// The collection the list shows, while the selected row is a snippet in it.
    var listedCollectionOfSelection: CollectionSummary? { listedCollection(of: selection.selectedRow) }

    /// The collection the list shows, while `row` is a snippet in it: Remove from “Prompts” takes it out.
    func listedCollection(of row: QuickAccessRow?) -> CollectionSummary? {
        guard case .collection(let id) = list, let row, row.facet == .memo, row.collectionIDs.contains(id) else {
            return nil
        }
        return collections.first { $0.id == id }
    }

    /// ⌘⌫ and the actions menu's Move to Recently Deleted: the clip or snippet selected when asked goes to Recently
    /// Deleted, a manual deletion the library keeps recoverable for a while. Its card leaves the strip at once, so that
    /// ⌘⌫ pressed again acts on the clip that took its place, and the task returned moves it in the library, after any
    /// move still under way there. A clip's snippet stays, as does a snippet's clip: each is a facet of its own.
    ///
    /// A move the library refuses puts the card back and says so, and VoiceOver hears it. The card is selected again
    /// only while the selection is still where the move left it: a person who stepped on meanwhile keeps the clip they
    /// chose, so Return never acts on one they moved away from. A move that succeeds says so, and VoiceOver hears what
    /// went; the task gives what an undo needs. A showing closed meanwhile gets no undo: the move stands, in Recently
    /// Deleted.
    func moveToRecentlyDeleted(_ target: CopyTarget) -> Task<QuickAccessDeletion?, Never>? {
        guard isOpen, copyTarget == target, let currentSession = session,
              let lifecycle = services()?.lifecycle else { return nil }
        let title = selection.rows.first { $0.ref == target.ref }?.title ?? ""
        guard let removed = selection.removeRows(of: target.ref) else { return nil }
        let hidden = HiddenFacet(target.ref)
        hiddenFacets.insert(hidden)
        rowsWereTakenOff(removed)
        return Task {
            let moved = await lifecycle.moveToRecentlyDeleted(target.ref)
            guard let moved else {
                // A refused move takes nothing away, from this list or any other.
                hiddenFacets.remove(hidden)
                guard isOpen, session === currentSession else { return nil }
                putRowsBackInOrder(removed, reselectingWhileSelectionIs: removed.successorID)
                saveMessage = "This item could not be moved to Recently Deleted."
                announce?("“\(title)” could not be moved to Recently Deleted")
                return nil
            }
            guard isOpen, session === currentSession else { return nil }
            saveMessage = "Moved to Recently Deleted"
            announce?("Moved “\(title)” to Recently Deleted")
            return QuickAccessDeletion(moved: moved, ref: target.ref, title: title, rows: removed, lifecycle: lifecycle)
        }
    }

    /// Undo Move to Recently Deleted, as ⌘Z or the actions menu asks: what the move took comes back from Recently
    /// Deleted, to where it was in the strip while the strip lists what it listed then, or with the list read again
    /// otherwise. It is selected again only while the selection is where it was when the undo was asked for. Nothing
    /// comes back from a library other than the one it was moved in, nor into a closed showing.
    func undoMoveToRecentlyDeleted(_ deletion: QuickAccessDeletion) async -> Bool {
        guard isOpen, let currentSession = session else { return false }
        guard let lifecycle = services()?.lifecycle, lifecycle === deletion.lifecycle else {
            saveMessage = "The library changed. This item is still in Recently Deleted there."
            announce?("“\(deletion.title)” could not be recovered here")
            return false
        }
        failure = nil
        let askedFrom = selection.selectedID
        let recovered = await lifecycle.recover(deletion.moved)
        guard isOpen, session === currentSession else { return recovered }
        guard recovered else {
            saveMessage = "This item could not be recovered. It is still in Recently Deleted."
            announce?("“\(deletion.title)” could not be recovered")
            return false
        }
        hiddenFacets.remove(HiddenFacet(deletion.ref))
        putRowsBackInOrder(deletion.rows, reselectingWhileSelectionIs: askedFrom)
        saveMessage = "Recovered from Recently Deleted"
        announce?("Recovered “\(deletion.title)”")
        return true
    }

    /// The actions menu's Remove from “Prompts”, in that collection's list: the snippet selected when asked leaves the
    /// collection, keeping its others and staying in Snippets, and its card leaves the list. Nothing is deleted.
    func removeFromListedCollection(_ target: CopyTarget) async {
        guard let collection = listedCollection(of: selection.rows.first { $0.ref == target.ref }) else { return }
        await save(target, placing: .collection(collection))
    }

    /// After rows left the list: a selection that moved takes the save status and its undo along; an emptied list
    /// says why it is empty; a preview follows the selection, and closes with nothing left to select.
    private func rowsWereTakenOff(_ removed: SelectionCoordinator.RemovedRows) {
        if removed.selectedID != nil {
            failure = nil
            clearSaveStatus()
        }
        if !showsRecentClips { totalMatches = max(0, totalMatches - removed.entries.filter { !$0.row.isFrequent }.count) }
        if selection.rows.isEmpty { phase = showsRecentClips ? .noContent : emptyPhase }
        dropDetailsOfUnlistedRows()
        if isPreviewExpanded, selection.selection == nil {
            isPreviewExpanded = false
            loadPreview()
            onPreviewCollapsed?()
        } else {
            followSelection()
        }
    }

    /// Rows a move took, back where they were while the list is the one they left; false when it is another, which
    /// lists them, if they belong there, once it is read again. The one that was selected is selected again only while
    /// the selection is still `expected`.
    @discardableResult
    private func putRowsBack(_ removed: SelectionCoordinator.RemovedRows,
                             reselectingWhileSelectionIs expected: QuickAccessRow.ID?) -> Bool {
        let selected = selection.selectedID
        guard selection.restore(removed, reselectingWhileSelectionIs: expected) else { return false }
        if !showsRecentClips { totalMatches += removed.entries.filter { !$0.row.isFrequent }.count }
        if !selection.rows.isEmpty, phase == .noContent || phase == .noResults { phase = .results }
        if selection.selectedID != selected {
            failure = nil
            clearSaveStatus()
        }
        followSelection()
        return true
    }

    /// The list read again, for a clip that came back to a list read without it: the recent clips without moving the
    /// selection, any other list from its start.
    private func relist() {
        if showsRecentClips { recentClipsChanged() } else { reload() }
    }

    /// Rows put back where they were, and then, for the recent clips, read again from the store: a place remembered
    /// can be out of date by then, after other moves or a refresh, and the store holds their order.
    private func putRowsBackInOrder(_ removed: SelectionCoordinator.RemovedRows,
                                    reselectingWhileSelectionIs expected: QuickAccessRow.ID?) {
        guard putRowsBack(removed, reselectingWhileSelectionIs: expected) else { return relist() }
        if showsRecentClips { recentClipsChanged() }
    }

    func loadMoreIfNeeded(visibleRow index: Int) {
        guard hasMoreRows, loadingMore == nil, phase == .results, index >= selection.rows.count - 10,
              let search = services()?.search, let generation = currentGeneration else { return }
        // The search's own rows follow the frequent wing, which is no page of it.
        let request = searchRequest(generation: generation, offset: selection.rows.count - selection.frequentCount)
        loadingMore = Task {
            defer { if self.currentGeneration == generation { self.loadingMore = nil } }
            do {
                for try await page in search.search(request) where page.isComplete {
                    guard self.isCurrent(generation) else { return }
                    let listed = self.selection.rows.count
                    let order = self.collections.map(\.id)
                    self.selection.append(self.listable(page.results.map {
                        Self.row(from: $0, order: order, searchOrder: request.order)
                    }),
                                          generation: generation)
                    self.totalMatches = page.totalMatches
                    // A page whose rows are all listed already, as when a clip copied again moved up into the
                    // list, would come back the same however often it is asked for.
                    if self.selection.rows.count == listed { self.pagingStopped = true }
                }
            } catch {
                // The rows already shown stay usable; the next scroll asks again.
            }
        }
    }

    private var currentGeneration: UInt64? {
        guard isOpen, let session, session.queryGeneration == selection.generation else { return nil }
        return session.queryGeneration
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        !Task.isCancelled && currentGeneration == generation
    }

    private func nextRecentLoadSequence() -> UInt64 {
        recentLoadSequence &+= 1
        return recentLoadSequence
    }

    /// Starts a paste session and reloads. Only an opening panel records the front app window as the target; a
    /// later session keeps the previous session's target, or has none. Each session's checks run once, here, and
    /// never ask for access.
    private func startSession(recordingTarget: Bool) {
        let previousTarget = pasteTarget
        session?.end()
        if let paste = services()?.paste {
            let session = recordingTarget ? paste.beginSession() : paste.beginSession(target: previousTarget)
            self.session = session
            pasteTarget = session.target
            directPaste = paste.availability(for: session)
        } else {
            session = nil
            pasteTarget = nil
            directPaste = nil
        }
        readFrequentWing()
        readRecentUses()
        readCollections()
        reload()
    }

    /// Starts the session's one read of the frequent wing's candidates, which every list of the session takes its wing
    /// from: uses recorded while the panel is open show the next time it opens. A read that fails finds none, and the
    /// recent clips are listed without a wing.
    private func readFrequentWing() {
        frequentRead?.cancel()
        frequentRead = nil
        guard frequentWingFirstScreen != nil, let services = services(), let usage = services.usage else { return }
        let repository = services.repository
        frequentRead = Task {
            do {
                let uses = try await usage.frequent(minimumCount: Self.frequentMinimumUses,
                                                    since: Date(timeIntervalSinceNow: -Self.frequentWindow),
                                                    limit: Self.frequentCandidateLimit)
                try Task.checkCancellation()
                let items = try await repository.summaries(for: uses.map(\.itemID))
                return Self.frequentCandidates(uses, items)
            } catch {
                return []
            }
        }
    }

    /// Starts the session's one read of the clips used from Keeptide last, by which every listing of the recent clips
    /// in the session places them: uses recorded while the panel is open count the next time it opens, so that no card
    /// moves under the pointer. A read that fails finds none, and the recent clips go by their copies alone. The clips'
    /// summaries are the session's too: one placed only by its use that changes meanwhile, moved to Recently Deleted
    /// or saved as a snippet, shows as it was until the panel opens again, as the wing's clips do.
    private func readRecentUses() {
        recentUseRead?.cancel()
        recentUseRead = nil
        guard let services = services(), let usage = services.usage else { return }
        let repository = services.repository
        recentUseRead = Task {
            do {
                let uses = try await usage.recentlyUsed(limit: Self.recentLimit)
                try Task.checkCancellation()
                guard !uses.isEmpty else { return RecentUses() }
                return RecentUses(uses: uses, clips: try await repository.summaries(for: uses.map(\.itemID)))
            } catch {
                return RecentUses()
            }
        }
    }

    private func reload() {
        cancelLoads()
        failure = nil
        clearSaveStatus()
        preview = nil
        // A review belongs to the query it was made under, even when the new one keeps the clip selected.
        dropCommandReview()
        guard isOpen, let services = services(), let session else {
            selection = SelectionCoordinator()
            dropDetailsOfUnlistedRows()
            phase = .libraryUnavailable
            indexNotice = nil
            return
        }
        let generation = session.advanceQueryGeneration()
        selection.beginGeneration(generation)
        totalMatches = 0
        pagingStopped = false
        phase = .loading
        if showsRecentClips {
            indexNotice = nil
            let sequence = nextRecentLoadSequence()
            loading = Task {
                await loadRecent(services.repository, generation: generation, sequence: sequence, isRefresh: false)
            }
        } else {
            let request = searchRequest(generation: generation, offset: 0)
            loading = Task { await loadSearch(services.search, request) }
        }
    }

    /// The search for the list: `.all` searches every clip and memo; the memo lists search memos, within a collection
    /// or among the favorites when asked, listed by their last use.
    private func searchRequest(generation: UInt64, offset: Int) -> SearchRequest {
        var request = SearchRequest(query: query, kinds: kinds, generation: generation, offset: offset,
                                    limit: Self.pageSize)
        switch list {
        case .all:
            // An empty All browse is chronological by activity, including while a type filter is active. A textual
            // query continues to rank by relevance.
            if ParsedQuery(query).isEmpty { request.order = .lastActivity }
        case .snippets:
            request.scope = .memo
            request.order = .lastUsed
        case .collection(let id):
            request.scope = .memo
            request.collection = .collection(id)
            request.order = .lastUsed
        }
        request.favoritesOnly = favoritesOnly
        return request
    }

    /// Whether only the index can tell the list: a collection, or the favorites. Clips, and memos browsed bare,
    /// can be read from the store.
    private var listNeedsTheIndex: Bool {
        switch list {
        case .all: false
        case .snippets: favoritesOnly
        case .collection: true
        }
    }

    /// Whether the list can be read from the store while the index cannot serve it: memos browsed bare.
    private var listReadsFromTheStore: Bool {
        list == .snippets && !favoritesOnly && ParsedQuery(query).isEmpty && kinds.isEmpty
    }

    /// What an empty page means: under `.all`, or with a query or a type filter, nothing matched; a memo list
    /// browsed bare is empty because there is nothing in it yet.
    private var emptyPhase: QuickAccessPhase {
        list != .all && ParsedQuery(query).isEmpty && kinds.isEmpty ? .noContent : .noResults
    }

    private func loadRecent(
        _ repository: ContentRepository, generation: UInt64, sequence: UInt64, isRefresh: Bool
    ) async {
        // The request sequence, independent of task cancellation, prevents an opening's older snapshot from replacing
        // a refresh that started after it and finished first.
        let candidates = await frequentCandidates()
        let activity = try? await repository.recentActivity(limit: Self.recentLimit)
        guard isCurrent(generation), recentLoadSequence == sequence else { return }
        // A refresh that fails keeps the clips already listed.
        if activity == nil, isRefresh, phase != .loading { return }
        let rows = ledByFrequentWing(listable((activity ?? []).compactMap {
            Self.row(from: $0.item, date: $0.date)
        }),
                                     candidates: candidates)
        applyRows(rows, generation: generation, isComplete: true)
        phase = activity == nil ? .libraryUnavailable : (rows.isEmpty ? .noContent : .results)
        announceListIfNeeded()
    }

    private func loadSearch(
        _ search: (any QuickAccessSearch)?, _ request: SearchRequest, refreshing rowCount: Int? = nil
    ) async {
        let generation = request.generation
        // Activity order depends on the usage mirror in the search index. Wait for a pending mirror before both the
        // first filtered browse and a refresh; relevance-ranked searches intentionally do not wait or reorder.
        if request.order == .lastActivity, let synchronize = services()?.synchronizeSearch {
            do {
                try await synchronize()
            } catch {
                // The current index remains useful. In particular, an unavailable index must not be rebuilt here.
            }
            guard isCurrent(generation) else { return }
        }
        guard let search else {
            if isCurrent(generation) { await showListWithoutTheIndex(generation, notice: .searchUnavailable) }
            return
        }
        let candidates = await frequentCandidates()
        if let rowCount {
            await refreshSearch(search, request, rowCount: rowCount, candidates: candidates)
            return
        }
        var receivedPage = false
        do {
            for try await page in search.search(request) {
                guard isCurrent(generation) else { return }
                receivedPage = true
                if let notice = Self.notice(for: page.indexState), listReadsFromTheStore || listNeedsTheIndex {
                    await showListWithoutTheIndex(generation, notice: notice)
                    return
                }
                let order = collections.map(\.id)
                let found = page.results.map { Self.row(from: $0, order: order, searchOrder: request.order) }
                let listed = listable(found)
                let rows = ledByFrequentWing(listed, candidates: candidates)
                applyRows(rows, generation: generation, isComplete: page.isComplete, keepsChosenRow: true)
                // What an index that has not caught up still finds is no match any more.
                totalMatches = max(0, page.totalMatches - (found.count - listed.count))
                indexNotice = Self.notice(for: page.indexState)
                phase = !rows.isEmpty ? .results : (page.isComplete ? emptyPhase : .loading)
                if page.isComplete { announceListIfNeeded() }
            }
            if !receivedPage, isCurrent(generation) {
                keepExistingSearchRowsUsable(generation, notice: indexNotice)
            }
        } catch {
            guard isCurrent(generation) else { return }
            await showListWithoutTheIndex(generation, notice: .searchUnavailable)
        }
    }

    /// Refreshes as many rows as the panel already made visible, without exceeding SearchService's per-request
    /// limit. Applying the accumulated replacement once keeps the current selection stable across page boundaries.
    private func refreshSearch(
        _ search: any QuickAccessSearch, _ request: SearchRequest, rowCount: Int,
        candidates: [QuickAccessRow?]?
    ) async {
        let generation = request.generation
        var offset = 0
        var found: [SearchResult] = []
        var seen: Set<ContentRef> = []
        var totalMatches = 0
        var indexState: SearchIndexState = .ready
        var receivedPage = false
        var readingSelectionPage = false
        do {
            while true {
                var pageRequest = request
                pageRequest.offset = offset
                pageRequest.limit = readingSelectionPage
                    ? min(Self.pageSize, totalMatches - offset)
                    : min(1_000, rowCount - found.count)
                var completedPage: SearchPage?
                for try await page in search.search(pageRequest) {
                    guard isCurrent(generation) else { return }
                    completedPage = page
                    if page.isComplete { break }
                }
                guard let page = completedPage else { break }
                receivedPage = true
                if let notice = Self.notice(for: page.indexState), listReadsFromTheStore || listNeedsTheIndex {
                    await showListWithoutTheIndex(generation, notice: notice)
                    return
                }
                found.append(contentsOf: page.results.filter { seen.insert($0.ref).inserted })
                totalMatches = page.totalMatches
                indexState = page.indexState
                offset += page.results.count
                if page.results.isEmpty || offset >= page.totalMatches { break }
                if found.count >= rowCount {
                    // A new head can displace the selected row. Check one more page for it in the current index.
                    guard !readingSelectionPage, let selected = selection.selectedRow,
                          !selected.isFrequent, !seen.contains(selected.ref) else { break }
                    readingSelectionPage = true
                }
            }

            guard isCurrent(generation) else { return }
            guard receivedPage else {
                keepExistingSearchRowsUsable(generation, notice: indexNotice)
                return
            }
            let order = collections.map(\.id)
            let rowsFound = found.map { Self.row(from: $0, order: order, searchOrder: request.order) }
            let listed = listable(rowsFound)
            let rows = ledByFrequentWing(listed, candidates: candidates)
            pagingStopped = false
            applyRows(rows, generation: generation, isComplete: true)
            self.totalMatches = max(0, totalMatches - (rowsFound.count - listed.count))
            indexNotice = Self.notice(for: indexState)
            phase = rows.isEmpty ? emptyPhase : .results
            announceListIfNeeded()
        } catch {
            guard isCurrent(generation) else { return }
            keepExistingSearchRowsUsable(generation, notice: .searchUnavailable)
        }
    }

    /// A refresh failure must not erase a usable list or leave the panel looking as though its first page still loads.
    private func keepExistingSearchRowsUsable(_ generation: UInt64, notice: IndexNotice?) {
        guard isCurrent(generation) else { return }
        indexNotice = notice
        phase = selection.rows.isEmpty ? emptyPhase : .results
        announceListIfNeeded()
    }

    /// Lists what can be listed without the index: memos from the store for Snippets browsed bare, and otherwise
    /// nothing, with the notice saying why.
    private func showListWithoutTheIndex(_ generation: UInt64, notice: IndexNotice) async {
        if listReadsFromTheStore, let repository = services()?.repository {
            let summaries = try? await repository.recent(limit: Self.recentLimit)
            guard isCurrent(generation) else { return }
            if let summaries {
                let rows = listable(summaries.compactMap(Self.memoRow(from:)))
                applyRows(rows, generation: generation, isComplete: true)
                totalMatches = rows.count
                indexNotice = notice
                phase = rows.isEmpty ? .noContent : .results
                announceListIfNeeded()
                return
            }
        }
        applyRows([], generation: generation, isComplete: true)
        indexNotice = notice
        phase = .noResults
        announceListIfNeeded()
    }

    /// "Snippets, 4 items": the list a change of list shows, and how many it holds, once its first page is in. The
    /// recent clips count without the frequent wing, which repeats some of them.
    private func announceListIfNeeded() {
        guard announcesList, isOpen, phase != .loading else { return }
        announcesList = false
        let name: String
        switch list {
        case .all: name = "All"
        case .snippets: name = "Snippets"
        case .collection: name = collectionName ?? "Collection"
        }
        let count = showsRecentClips ? selection.rows.count - selection.frequentCount : totalMatches
        let items = switch count {
        case 0: "no items"
        case 1: "1 item"
        default: "\(count) items"
        }
        announce?("\(name), \(items)")
    }

    /// The session's frequent candidates, once its one read of them is done, for a list that has a frequent wing. A
    /// list loads them before its rows, so that the two show together and the film does not jump. nil, without
    /// waiting, when the list has no wing: a query with words lists its results alone, and a session without a first
    /// screen or without usage reads none.
    private func frequentCandidates() async -> [QuickAccessRow?]? {
        guard let read = frequentRead, list == .all, ParsedQuery(query).isEmpty else { return nil }
        return await read.value
    }

    /// The clips used from Keeptide last, as the session read them; none without the read.
    private func recentUses() async -> RecentUses {
        guard let read = recentUseRead else { return RecentUses() }
        return await read.value
    }

    /// The clips used from Keeptide last: their uses, the latest first, and the summaries of those that can still be
    /// listed.
    private struct RecentUses: Sendable {
        var uses: [UsageSummary] = []
        var clips: [ItemSummary] = []
    }

    /// `rows` led by the frequent wing drawn from `candidates`. Without a filter the wing lists those of the first
    /// `frequentLimit` candidates that can show, and leaves a rank that cannot show empty; with one, the first
    /// `frequentLimit` of every candidate that match it. Either way it leaves out the clips among the first of `rows`
    /// that the band shows whole as it opens beside the wing. It lists them from the least used to the most used, which
    /// stands beside the newest clip. There is no wing without candidates, nor over no rows.
    private func ledByFrequentWing(_ rows: [QuickAccessRow], candidates: [QuickAccessRow?]?) -> [QuickAccessRow] {
        guard let candidates, let shownWhole = frequentWingFirstScreen, !rows.isEmpty else { return rows }
        let pool = kinds.isEmpty ? Array(candidates.prefix(Self.frequentLimit)) : candidates
        let ranked = pool.compactMap { $0 }.filter { isListable($0) && (kinds.isEmpty || kinds.contains($0.kind)) }
            .prefix(Self.frequentLimit)
        // How many of the newest clips the band shows whole depends on the wing before them: a wing that reaches the
        // middle puts the newest clip there, and a shorter one leaves it further left, with more of them whole. So the
        // wing is first taken without as many as the band shows beside every ranked clip, the fewest, and taken again
        // without as many as its own length leaves whole while those are more. A wing that shrinks never shows fewer,
        // so this ends, within a round for each length the wing can have.
        var firstScreen = -1
        var wing: [QuickAccessRow] = []
        var shown = max(0, shownWhole(ranked.count))
        while shown > firstScreen {
            firstScreen = shown
            let firstScreenClips = Set(rows.prefix(firstScreen).map(\.ref))
            wing = ranked.filter { !firstScreenClips.contains($0.ref) }
            shown = max(0, shownWhole(wing.count))
        }
        return wing.reversed() + rows
    }

    /// Lists a page of rows. Every page goes through here, so that what the panel shows for a row stays with the
    /// selection whatever the page did to it: details of clips no longer listed go, and so does a review or a preview
    /// of a row that is no longer selected.
    private func applyRows(_ rows: [QuickAccessRow], generation: UInt64, isComplete: Bool,
                           keepsChosenRow: Bool = false) {
        let selected = selection.selectedID
        selection.apply(listable(rows), generation: generation, isComplete: isComplete, keepsChosenRow: keepsChosenRow)
        // A page that moves the selection to another row, or loses it, as a refresh without the clip does, takes the
        // save of the row that was selected along.
        if selection.selectedID != selected { clearSaveStatus() }
        dropDetailsOfUnlistedRows()
        followSelection()
    }

    /// `rows` without those moved to Recently Deleted from this showing, nor, in a collection's list, the snippets
    /// taken out of it.
    private func listable(_ rows: [QuickAccessRow]) -> [QuickAccessRow] {
        hiddenFacets.isEmpty && leftCollections.isEmpty ? rows : rows.filter(isListable)
    }

    private func isListable(_ row: QuickAccessRow) -> Bool {
        let facet = HiddenFacet(row.ref)
        if hiddenFacets.contains(facet) { return false }
        guard case .collection(let id) = list else { return true }
        return leftCollections[id]?.contains(facet) != true
    }

    /// A clip that left the list takes its detail, and any read of it, along.
    private func dropDetailsOfUnlistedRows() {
        let listed = Set(selection.rows.map(\.ref))
        for ref in detailLoads.keys where !listed.contains(ref) {
            detailLoads.removeValue(forKey: ref)?.cancel()
        }
        for ref in details.keys where !listed.contains(ref) {
            details[ref] = nil
        }
    }

    private func selectionChanged() {
        failure = nil
        clearSaveStatus()
        followSelection()
    }

    /// A save's message and its undo belong to the clip selected when it was saved. Once another clip, query or filter
    /// takes its place, Undo Save as Snippet would remove a snippet the user is no longer looking at, so both go.
    private func clearSaveStatus() {
        saveMessage = nil
        savedUndo = nil
        canUndoSave = false
    }

    /// The clipboard is written, so the review, if any, is done with. The panel closes on `onCompleted`.
    private func complete(_ completion: QuickAccessCompletion) {
        commandReview = nil
        reviewedAction = nil
        onCompleted?(completion)
    }

    private func dropCommandReview() {
        guard commandReview != nil else { return }
        commandReview = nil
        reviewedAction = nil
        onCommandReviewChanged?()
    }

    /// Keeps what the panel shows for a row on the selected row. A command review of another clip, or of a clip that
    /// is gone, is dropped; a clip listed in both wings keeps its review from one copy to the other, since both hold
    /// the same content. An open preview never shows another clip's content, and it collapses when the selected row is
    /// gone.
    private func followSelection() {
        if let reviewedAction, selection.selection != reviewedAction.target.ref { dropCommandReview() }
        // What is made in the background for a card the column no longer shows stops, however the card went: a list
        // that leaves nothing selected loads no preview.
        dropTranslationWhileViewed(keeping: translationColumnRef)
        dropTextWhileViewed(keeping: textColumnRef)
        guard isPreviewExpanded else { return }
        if selection.selectionLost {
            isPreviewExpanded = false
            loadPreview()
            onPreviewCollapsed?()
        } else if selection.selection != previewedRef {
            loadPreview()
        }
    }

    private func loadPreview() {
        previewGeneration &+= 1
        let generation = previewGeneration
        previewing?.cancel()
        previewing = nil
        readSavedText()
        readSavedTranslation()
        loadingOriginalPreview?.cancel()
        loadingOriginalPreview = nil
        isLoadingOriginalPreview = false
        previewMessage = nil
        preview = nil
        previewedRef = nil
        guard isPreviewExpanded, let ref = selection.selection, let repository = services()?.repository else { return }
        previewedRef = ref
        let row = selection.rows.first { $0.ref == ref }
        let kind = row?.kind ?? .other
        let previewService = services()?.preview
        // A store-backed preview service handles every supported type. The fallback
        // preserves text preview for lightweight test sessions without one.
        guard kind == .text || kind == .url || previewService != nil else {
            preview = .info(kind: kind, sourceApp: row?.sourceApp)
            return
        }
        previewing = Task {
            let content: PreviewContent
            do {
                if let previewService {
                    let loaded = try await previewService.preview(
                        for: ref,
                        kind: kind,
                        maximumImagePixels: Self.previewImagePixels
                    )
                    if case .info(let loadedKind, nil) = loaded {
                        content = .info(kind: loadedKind, sourceApp: row?.sourceApp)
                    } else {
                        content = loaded
                    }
                } else {
                    let resolved = try await repository.read(ref)
                    content = await Task.detached(priority: .userInitiated) { Self.preview(of: resolved, row: row) }.value
                }
            } catch {
                content = .failed(.contentUnavailable)
            }
            guard !Task.isCancelled,
                  self.previewedRef == ref,
                  self.previewGeneration == generation,
                  self.isPreviewExpanded else { return }
            self.preview = content
            self.readTranslationLanguages()
        }
    }

    private func cancelLoads() {
        previewGeneration &+= 1
        recentLoadSequence &+= 1
        readingSavedText?.cancel()
        readingSavedText = nil
        loading?.cancel()
        loading = nil
        refreshing?.cancel()
        refreshing = nil
        loadingMore?.cancel()
        loadingMore = nil
        previewing?.cancel()
        previewing = nil
        loadingOriginalPreview?.cancel()
        loadingOriginalPreview = nil
        isLoadingOriginalPreview = false
        previewMessage = nil
        previewedRef = nil
    }

    nonisolated private static func preview(of content: ResolvedContent, row: QuickAccessRow?) -> PreviewContent {
        guard content.isActionable else { return .failed(.contentUnavailable) }
        guard let text = ClipboardTextDecoder.preview(content.representations, maximumBytes: previewByteLimit) else {
            return .info(kind: row?.kind ?? .other, sourceApp: row?.sourceApp)
        }
        return .text(text.text, isTruncated: text.isTruncated)
    }

    private static func notice(for state: SearchIndexState) -> IndexNotice? {
        switch state {
        case .rebuilding: .rebuilding
        case .unavailable: .searchUnavailable
        case .ready, .updating: nil
        }
    }

    /// The frequent wing's candidates in rank order: each the row of its clip with its use count, or nil where the clip
    /// cannot show, as when it was deleted or left the history. An item ranked twice keeps its first place.
    private static func frequentCandidates(_ uses: [UsageSummary], _ items: [ItemSummary]) -> [QuickAccessRow?] {
        let itemsByID = Dictionary(items.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        var ranked = Set<ItemID>()
        return uses.filter { ranked.insert($0.itemID).inserted }.map { use in
            guard var row = itemsByID[use.itemID].flatMap({ Self.row(from: $0) }) else { return nil }
            row.frequentUses = use.useCount
            return row
        }
    }

    private static func row(from summary: ItemSummary, date: Date? = nil) -> QuickAccessRow? {
        guard let history = summary.history else { return nil }
        return QuickAccessRow(ref: history, title: summary.title, snippet: nil, kind: summary.kind,
                              sourceApp: summary.sourceApp, date: date ?? summary.lastCopiedAt,
                              savedAsMemo: summary.memo != nil, hasExplicitMemoTitle: false,
                              isPartiallyIndexed: false, isTextUnavailable: false)
    }

    /// `order` is the collections' order in the sidebar, which a snippet's own collections are put in.
    private static func row(
        from result: SearchResult, order: [CollectionID], searchOrder: SearchOrder? = nil
    ) -> QuickAccessRow {
        let date = searchOrder == .lastActivity
            ? max(result.lastCopiedAt, result.lastUsedAt ?? result.lastCopiedAt)
            : result.lastCopiedAt
        return QuickAccessRow(ref: result.ref, title: result.title, snippet: result.snippet, kind: result.kind,
                              sourceApp: result.sourceApp, date: date,
                              savedAsMemo: result.savedAsMemo,
                              hasExplicitMemoTitle: result.hasExplicitMemoTitle,
                              isPartiallyIndexed: result.isPartiallyIndexed,
                              isTextUnavailable: result.isTextUnavailable,
                              collectionIDs: CollectionBadge.ordered(result.collectionIDs, by: order),
                              isFavorite: result.isFavorite,
                              foundInImageText: result.kind == .image && result.matchedFields.contains(.body)
                                  && !result.matchedFields.contains(.title))
    }

    /// A memo's row from the store, for when the index cannot serve Snippets; its collection and favorite are not
    /// known there.
    private static func memoRow(from summary: ItemSummary) -> QuickAccessRow? {
        guard let memo = summary.memo else { return nil }
        return QuickAccessRow(ref: memo, title: displayTitle(summary), snippet: nil, kind: summary.kind,
                              sourceApp: summary.sourceApp, date: summary.lastCopiedAt,
                              savedAsMemo: false, hasExplicitMemoTitle: hasExplicitMemoTitle(summary),
                              isPartiallyIndexed: false, isTextUnavailable: false)
    }

    private static func displayTitle(_ summary: ItemSummary) -> String {
        guard let title = summary.memoTitle,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return summary.title }
        return title
    }

    private static func hasExplicitMemoTitle(_ summary: ItemSummary) -> Bool {
        guard let title = summary.memoTitle else { return false }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// The status text quick access shows, kept apart from the view so it can be tested.
enum QuickAccessStatus {
    struct Message: Equatable {
        let text: String
        let detail: String?
    }

    static let rebuilding = "Index is rebuilding — results may be incomplete"

    /// What an empty result area says.
    static func empty(phase: QuickAccessPhase, notice: IndexNotice?, list: QuickAccessList = .all,
                      favoritesOnly: Bool = false, collectionName: String? = nil) -> Message {
        let place = list == .snippets ? "Snippets" : (collectionName ?? "this collection")
        switch phase {
        case .noContent:
            switch list {
            case .all:
                return Message(text: "No clips yet. Copy something and it shows up here.", detail: nil)
            case .snippets:
                return Message(text: favoritesOnly ? "No favorites yet. Mark a snippet with ⌘D."
                                                   : "No snippets yet. Save a clip with ⌘S.", detail: nil)
            case .collection:
                return Message(text: favoritesOnly ? "No favorites in \(place) yet."
                                                   : "Nothing in \(place) yet. Switch to All (⌘[), pick a clip and press ⇧⌘M.",
                               detail: nil)
            }
        case .libraryUnavailable:
            return Message(text: "Library unavailable", detail: "Recent clips appear here once the library opens.")
        case .noResults:
            if list == .all {
                if notice == .searchUnavailable { return Message(text: "Search is unavailable — recent clips are still here", detail: nil) }
                return Message(text: "No results", detail: notice == .rebuilding ? rebuilding : nil)
            }
            // A collection or the favorites can be told only by the index; Snippets can be searched while it rebuilds.
            let onlyTheIndexTells = favoritesOnly || list != .snippets
            if onlyTheIndexTells, notice == .rebuilding {
                return Message(text: favoritesOnly ? "Index is rebuilding — favorites are unavailable for a moment."
                                                   : "Index is rebuilding — this list is unavailable for a moment.", detail: nil)
            }
            if notice == .searchUnavailable {
                return Message(text: favoritesOnly ? "Search is unavailable — favorites need the index."
                                                   : "Search is unavailable — this list needs the index.", detail: nil)
            }
            return Message(text: "No results in \(place)",
                           detail: notice == .rebuilding ? rebuilding : "Switch to All to search everything.")
        default:
            return Message(text: "Searching…", detail: nil)
        }
    }

    /// What the toolbar says over rows that are on screen, in place of Return's hint. An index that is rebuilding
    /// takes no such place: the toolbar says so after the filters.
    static func line(selectionLost: Bool, phase: QuickAccessPhase, isComplete: Bool) -> String? {
        if selectionLost { return "The selected item is no longer in the results" }
        if phase == .loading || !isComplete { return "Searching…" }
        return nil
    }
}
