import CoreGraphics
import Foundation
import Observation

/// Makes text from items and keeps it beside them on this Mac: the text recognized in images, and translations of
/// items' text.
///
/// It starts one job per item and operation in `jobs`, so a newer request stops the one under way, and saves each
/// job's final snapshot once in the store, as the snapshot's `saveDecision` says, under the store generation the
/// library opened with: a whole result replaces the one before, even one that found nothing. Saves for one item land
/// in the order their jobs ended. It remembers what each item shows for each operation in this session, for the
/// content it was made from: how the latest job that had something to show ended. A job a person stopped, or one cut
/// off, leaves what the item showed before it; so does a job that failed after something was made of the item in this
/// session, and it says why. A surface shows a job while it runs, then its outcome, and otherwise what the store kept
/// from earlier sessions, which a failure leaves too. A request that reads the text in an image and translates it at
/// once is the image's recognition, and makes its translation too. A person's request to a cloud model starts once
/// they agree to send it, as Settings › AI says to ask, and nothing made in the background goes to one.
@MainActor
@Observable
final class DerivedTextCoordinator {
    /// How a job for an item and operation ended, where that is something to show.
    enum Outcome: Equatable, Sendable {
        /// The job ended with this text, made as the request asked, which is being saved: whole, or as far as it got
        /// before a person stopped it or it was cut off.
        case saving(String, DerivedTextRequest, status: DerivedTextStatus)
        /// What the job made, as saved beside its item.
        case saved(DerivedText)
        /// The engine found no text: what was kept before goes, an image is kept as having none, and a translation
        /// keeps nothing.
        case noText
        /// The job made this text as the request asked, whole or as far as it got, but the library couldn't keep it.
        case notSaved(String, DerivedTextRequest, status: DerivedTextStatus)
        /// Nothing was made, or what was made belongs to content that changed or went meanwhile, and nothing was made of
        /// this content earlier in this session. What the store kept from earlier sessions stays.
        case failed(GenerationError)
    }

    /// An outcome as an item shows it: with the content it was made from, and the request whose job ended so; and a
    /// later job that failed and left it, with why.
    private struct Shown {
        let request: DerivedTextRequest
        let outcome: Outcome
        let token: UUID
        var failure: (error: GenerationError, token: UUID, request: DerivedTextRequest)?
        /// What made it, as people see the engine; nil where that isn't known.
        var engine: String?

        var source: ContentRef { request.source }

        /// Something was made of the content: text, or that it has none.
        var isMade: Bool {
            if case .failed = outcome { return false }
            return true
        }
    }

    let jobs = JobCenter()
    /// What each item shows for each operation.
    private var outcomes: [GenerationKey: Shown] = [:]
    /// The request whose job ended last for each item and operation, of those whose ending decides what it shows.
    private var lastEnded: [GenerationKey: UUID] = [:]
    /// Requests waiting on what the store kept, which decides whether they start: the content each is for, and what was
    /// asked for last.
    private var waiting: [GenerationKey: (source: ContentRef, asked: Asked)] = [:]

    /// A wait a provider asked for before it is sent again a request it turned away for too many requests: for exactly
    /// this content, and for a translation, into the language it was to be in. `error` says whose, and until when.
    private struct Wait {
        let source: ContentRef
        let target: String?
        let error: GenerationError
    }

    /// The waits providers asked for, by item and operation, until their time has come: kept apart from what an item
    /// shows, which a request to another engine, or into another language, replaces meanwhile.
    private var waits: [GenerationKey: [Wait]] = [:]

    /// How many times every saved result was cleared (Settings' Clear Saved Results…): what was read of the store
    /// before the latest time is gone from it.
    private(set) var clearedResults = 0

    /// Translations of the text in images that wait for the image's recognition under way to end: for each image, the
    /// content the recognition is for, the language asked for, the engine a person chose to translate it with, and the
    /// recognition's own request when it makes the translation too.
    private var afterText: [GenerationKey: (source: ContentRef, target: Locale.Language,
                                            translator: (any TranslationEngine)?, sameRequest: UUID?)] = [:]

    /// Hears how a job whose result is kept without being shown ended, and the save that says whether the store took
    /// what it made: nil with nothing to keep.
    private typealias Unshown = (GenerationSnapshot, Task<Bool, Never>?) -> Void

    /// What a request waiting on the store starts, if the store kept nothing, with the engines a person chose for it:
    /// nil for this Mac's.
    private enum Asked {
        case extractText(keepingLineBreaks: Bool, using: (any TextRecognitionEngine)?)
        case translate(to: Locale.Language, using: (any TranslationEngine)?)
        /// A translation of the text in an image, whose text is recognized first, in this layout, when none is known.
        case translateImage(to: Locale.Language, keepingLineBreaks: Bool,
                            recognizingWith: (any TextRecognitionEngine)?, translatingWith: (any TranslationEngine)?)

        /// Whether it goes to a cloud model, which asks a person first.
        var sendsToCloud: Bool {
            switch self {
            case .extractText(_, let engine): engine.map { $0 is any SendingEngine } ?? false
            case .translate(_, let engine): engine.map { $0 is any SendingEngine } ?? false
            case .translateImage(_, _, let recognizer, let translator):
                (recognizer.map { $0 is any SendingEngine } ?? false)
                    || (translator.map { $0 is any SendingEngine } ?? false)
            }
        }
    }

    /// What this session knows of the text in an image.
    private enum TextInImage {
        case text(String)
        /// A recognition found none.
        case none
        /// A recognition is under way.
        case underWay
        /// Nothing yet, or a failure: the store may have kept text from before.
        case unknown
    }

    @ObservationIgnored private let store: DerivedTextStore
    @ObservationIgnored private let identity: StoreIdentity
    /// This Mac's engines. Everything made in the background uses them, and what a person asks for does unless they
    /// chose another engine for it.
    @ObservationIgnored private let recognizer: any TextRecognitionEngine
    @ObservationIgnored private let translator: any TranslationEngine
    /// The languages the person prefers, first first, as the system lists them.
    @ObservationIgnored private let preferredLanguages: @Sendable () -> [String]
    /// What Translate automatically and Extract text automatically make for the card a result column shows, until
    /// the card is left.
    @ObservationIgnored private var viewed: Set<GenerationKey> = []
    /// What Translate automatically and Extract text automatically are checking before they start, one at a time for
    /// an item.
    @ObservationIgnored private var checking: [GenerationKey: Check] = [:]

    /// A check made before a job starts in the background, and whether it is for the card a result column shows.
    private struct Check {
        let token: UUID
        let whileViewed: Bool
        let task: Task<Void, Never>
    }

    /// Counts the times Extract text automatically was turned off, so that a recognition made in the background whose
    /// end arrives after it isn't asked for again.
    @ObservationIgnored private var extractionRound = 0
    /// What Recognize Existing Images… is reading, by item: turning Extract text automatically off leaves it.
    @ObservationIgnored private var existing: [GenerationKey: GenerationJob] = [:]
    /// Counts the times that was stopped, so that a reading still waiting on the store as it is stopped starts nothing.
    @ObservationIgnored private var existingRound = 0
    @ObservationIgnored private let image: @Sendable (ContentRef) async throws -> CGImage
    /// How an image recognized in the background is read: scaled down, to spare this Mac.
    @ObservationIgnored private let backgroundImage: @Sendable (ContentRef) async throws -> CGImage
    @ObservationIgnored private let text: @Sendable (ContentRef) async throws -> String
    /// This Mac's clock: when a provider asked to wait, a failure says when trying again may help.
    @ObservationIgnored private let now: () -> Date
    /// The latest request for each item and operation, while its job runs or its result is saved. Only its ending
    /// changes what the item shows.
    @ObservationIgnored private var latest: [GenerationKey: (token: UUID, request: DerivedTextRequest)] = [:]
    /// The latest save for each item and operation, which a later save waits for. Closing the library waits for all.
    @ObservationIgnored private var saves: [GenerationKey: (token: UUID, task: Task<Void, Never>)] = [:]
    /// For each save under way, what its item shows again if the store doesn't take the text: what it showed before
    /// the job ended, as the saves before it came to.
    @ObservationIgnored private var restores: [UUID: Shown] = [:]
    @ObservationIgnored private var isClosed = false
    /// Asks before a person's request goes to a cloud model, as Settings › AI says. Without it nothing is asked, and so
    /// nothing goes to a cloud model: a request to an engine that would send it to one (`SendingEngine`) ends unsent.
    @ObservationIgnored private let consent: SendConsent?
    /// The questions waiting for a person's answer, by the item and operation whose column shows them.
    private var asking: [GenerationKey: Asking] = [:]
    /// The engine each job goes to, as people see it, by the token of its request, from the moment it starts until it
    /// ends: before a cloud model answers, its name is known only from here.
    @ObservationIgnored private var engineNames: [UUID: String] = [:]
    /// Where a person turned "Don't ask again" off for a question not answered yet: the same question asked again, as
    /// in another layout, starts with it off too, until it is answered, cancelled or stopped.
    @ObservationIgnored private var answersNotKept: [GenerationKey: (source: ContentRef, provider: ProviderPreset.ID,
                                                                     content: SentContent)] = [:]
    /// Requests whose question is being made ready: the text read, and looked at and estimated away from the main
    /// actor.
    private var preparing: [GenerationKey: (source: ContentRef, token: UUID, task: Task<Void, Never>)] = [:]

    /// What a person is asked before a request of theirs goes to a cloud model, and what starts once they send it.
    private struct Asking {
        let source: ContentRef
        let question: SendQuestion
        let askedUnder: SendConsent.AskedUnder
        let send: () -> Void
        /// Whether sending it keeps the answer, as its "Don't ask again" says: on as it is asked, where it offers that.
        var keepsAnswer: Bool
        /// The model it would go to, as people see it.
        let engine: String
    }

    /// `identity` is the store generation the library opened with; results are kept only under it. `image` reads an
    /// item's image at its full size, and `text` an item's text, as plain text. `consent` decides what a person is
    /// asked before a request of theirs goes to a cloud model; without it, none goes to one.
    init(store: DerivedTextStore, identity: StoreIdentity, recognizer: any TextRecognitionEngine,
         translator: any TranslationEngine,
         preferredLanguages: @escaping @Sendable () -> [String] = { Locale.preferredLanguages },
         image: @escaping @Sendable (ContentRef) async throws -> CGImage,
         backgroundImage: (@Sendable (ContentRef) async throws -> CGImage)? = nil,
         text: @escaping @Sendable (ContentRef) async throws -> String, consent: SendConsent? = nil,
         now: @escaping () -> Date = { Date() }) {
        self.consent = consent
        self.now = now
        self.preferredLanguages = preferredLanguages
        self.store = store
        self.identity = identity
        self.recognizer = recognizer
        self.translator = translator
        self.image = image
        self.backgroundImage = backgroundImage ?? image
        self.text = text
    }

    /// The job under way for exactly this content of an item. Nil when the job is for content it had before.
    func job(for source: ContentRef, operation: DerivedTextOperation) -> GenerationJob? {
        let key = Self.key(for: source, operation: operation)
        // Read first: whoever asks learns of the next job too, though `latest` isn't observed.
        let job = jobs.job(for: key)
        guard latest[key]?.request.source == source else { return nil }
        return job
    }

    /// What exactly this content of an item shows of the jobs that ended for it in this session. Nil when that is for
    /// content it had before.
    func outcome(for source: ContentRef, operation: DerivedTextOperation) -> Outcome? {
        guard let shown = outcomes[Self.key(for: source, operation: operation)], shown.source == source else {
            return nil
        }
        return shown.outcome
    }

    /// Whether what exactly this content shows is how its latest job ended, rather than what an earlier job made before
    /// a later one was stopped or failed.
    func showsLatestEnding(for source: ContentRef, operation: DerivedTextOperation) -> Bool {
        let key = Self.key(for: source, operation: operation)
        guard let shown = outcomes[key], shown.source == source else { return false }
        return shown.token == lastEnded[key]
    }

    /// The latest job's ending for exactly this content, while the item shows it: what the job made, or the failure that
    /// left what was made before. It tells one ending from another, so that a surface says each once; nil while the
    /// item shows something else, as text brought back by stopping a job.
    func latestEnding(for source: ContentRef, operation: DerivedTextOperation) -> UUID? {
        let key = Self.key(for: source, operation: operation)
        guard let shown = outcomes[key], shown.source == source, let ended = lastEnded[key],
              shown.token == ended || shown.failure?.token == ended else { return nil }
        return ended
    }

    /// Why the latest job for exactly this content failed, when it left what an earlier job of this session made of it,
    /// which the item still shows. Nil once a later job has ended, however it ended.
    func failure(for source: ContentRef, operation: DerivedTextOperation) -> GenerationError? {
        latestFailure(for: source, operation: operation)?.error
    }

    /// What the job that failed was asked to make, such as the language a translation was to be in: the latest job,
    /// when it failed and left what was made before, or the one whose failure exactly this content shows on its own.
    func failedRequest(for source: ContentRef, operation: DerivedTextOperation) -> DerivedTextRequest? {
        if let failure = latestFailure(for: source, operation: operation) { return failure.request }
        guard let shown = outcomes[Self.key(for: source, operation: operation)], shown.source == source,
              case .failed = shown.outcome else { return nil }
        return shown.request
    }

    /// The wait a provider asked for after it turned away, for too many requests, the request for exactly this content
    /// that one going to `providers` makes again: for a translation into `target`, or into any language without one.
    /// Until the time it said, the request isn't sent, however the item is asked for, and the column says why and how
    /// long is left. Nil for a request to another provider, or to this Mac, or for a translation into another language,
    /// and once the time has come. The latest of them, where several hold.
    func waitingFailure(for source: ContentRef, operation: DerivedTextOperation,
                        sendingTo providers: Set<ProviderPreset.ID>,
                        into target: Locale.Language? = nil) -> GenerationError? {
        guard !providers.isEmpty else { return nil }
        let holding = liveWaits(for: source, operation: operation, at: now()).filter { wait in
            guard let provider = wait.error.provider, providers.contains(provider) else { return false }
            guard let target, let waited = wait.target else { return true }
            return Locale.Language(identifier: waited).isSameLanguage(as: target)
        }
        return Self.latest(holding.map(\.error))
    }

    /// Whether a provider asked to wait before a request for exactly this content is made again, whichever provider
    /// and language: without one, nothing asked for it waits, and its engines needn't be looked at.
    func hasWaits(for source: ContentRef, operation: DerivedTextOperation) -> Bool {
        !liveWaits(for: source, operation: operation, at: now()).isEmpty
    }

    /// The waits kept for exactly this content whose time hasn't come.
    private func liveWaits(for source: ContentRef, operation: DerivedTextOperation, at now: Date) -> [Wait] {
        (waits[Self.key(for: source, operation: operation)] ?? []).filter {
            $0.source == source && Self.holds($0.error, at: now)
        }
    }

    /// Whether the wait `error` asks for holds at `now`: until the time it says, and no longer than a provider may
    /// ask to wait (`GenerationError.longestWait`), so that a clock set back doesn't hold a request longer.
    private static func holds(_ error: GenerationError, at now: Date) -> Bool {
        guard let left = error.notBefore?.timeIntervalSince(now) else { return false }
        return left > 0 && left <= TimeInterval(GenerationError.longestWait)
    }

    /// The failure whose wait ends last.
    private static func latest(_ failures: [GenerationError]) -> GenerationError? {
        failures.max { ($0.notBefore ?? .distantPast) < ($1.notBefore ?? .distantPast) }
    }

    /// The providers a request with `engine` goes to: its cloud model's; none for this Mac's.
    static func providers(of engine: Any?) -> Set<ProviderPreset.ID> {
        (engine as? any SendingEngine).map { [$0.model.provider] } ?? []
    }

    /// The wait that holds translating the image `source` into `target` with these engines, sent as
    /// `translateText(inImage:)` sends it: the translator's provider's, into that language; and while the image's text
    /// is yet to be read, that of the provider reading it, the translator's where it reads the image and translates in
    /// one request (`readingAndTranslating(with:_:)`). Text the store kept from before, which this session hasn't seen,
    /// may yet make reading it needless. `providers`, where given, are those the translation goes to, as a With menu's
    /// choice names them, whether or not its engine could be made.
    func waitingFailure(translatingImage source: ContentRef, into target: Locale.Language?,
                        recognizingWith reader: (any TextRecognitionEngine)?,
                        translatingWith translator: (any TranslationEngine)?,
                        sendingTo providers: Set<ProviderPreset.ID>? = nil) -> GenerationError? {
        let translating = waitingFailure(for: source, operation: .translate,
                                         sendingTo: providers ?? Self.providers(of: translator), into: target)
        guard needsReading(source) else { return translating }
        let reading = Self.readingAndTranslating(with: reader, translator).map { Self.providers(of: $0) }
            ?? Self.providers(of: reader)
        return Self.latest([translating, waitingFailure(for: source, operation: .extractText, sendingTo: reading)]
            .compactMap { $0 })
    }

    /// The wait that holds `asked` for `source`, asked for unless made. An image's translation waits here only for its
    /// translator: once the store has said that its text is yet to be read, its reader's wait ends it, as reading it
    /// would end it (`translateText(inImage:)`), so that the column says why.
    private func waitingFailure(_ asked: Asked, for source: ContentRef) -> GenerationError? {
        switch asked {
        case .extractText(_, let engine):
            waitingFailure(for: source, operation: .extractText, sendingTo: Self.providers(of: engine))
        case .translate(let target, let engine):
            waitingFailure(for: source, operation: .translate, sendingTo: Self.providers(of: engine), into: target)
        case .translateImage(let target, _, _, let translator):
            waitingFailure(for: source, operation: .translate, sendingTo: Self.providers(of: translator), into: target)
        }
    }

    /// What the job whose ending exactly this content shows was asked to make. Nil when it shows none.
    func shownRequest(for source: ContentRef, operation: DerivedTextOperation) -> DerivedTextRequest? {
        guard let shown = outcomes[Self.key(for: source, operation: operation)], shown.source == source else {
            return nil
        }
        return shown.request
    }

    /// What the job under way for exactly this content was asked to make. Nil without one.
    func runningRequest(for source: ContentRef, operation: DerivedTextOperation) -> DerivedTextRequest? {
        guard job(for: source, operation: operation) != nil else { return nil }
        return latest[Self.key(for: source, operation: operation)]?.request
    }

    private func latestFailure(for source: ContentRef, operation: DerivedTextOperation)
        -> (error: GenerationError, token: UUID, request: DerivedTextRequest)? {
        let key = Self.key(for: source, operation: operation)
        guard let shown = outcomes[key], shown.source == source, let failure = shown.failure,
              failure.token == lastEnded[key] else { return nil }
        return failure
    }

    /// What a job saved for exactly this content of an item, in this session or an earlier one; nil when there is
    /// nothing, or it can't be read.
    func savedResult(for source: ContentRef, operation: DerivedTextOperation) async -> DerivedText? {
        try? await store.result(for: source, operation: operation)
    }

    /// What earlier jobs kept of the operation for these items, for exactly their content: how whole each result is and
    /// its language. Nil when the store couldn't be read.
    func savedSummaries(of sources: [ContentRef],
                        operation: DerivedTextOperation) async -> [ContentRef: DerivedTextSummary]? {
        try? await store.summaries(of: sources, operation: operation)
    }

    /// The job under way and the outcome shown for exactly this content, as `job(for:operation:)` and
    /// `outcome(for:operation:)` give them, for an item's card.
    func cardState(for source: ContentRef, operation: DerivedTextOperation) -> (job: GenerationJob?, outcome: Outcome?) {
        let key = Self.key(for: source, operation: operation)
        let job = jobs.job(for: key)
        let shown = outcomes[key]
        return (latest[key]?.request.source == source ? job : nil, shown?.source == source ? shown?.outcome : nil)
    }

    /// Starts recognizing the text in an image item, in place of any recognition under way for it: with `engine`, as a
    /// person chose it, or else this Mac's. A cloud model reads it once the person agrees (`question(for:operation:)`),
    /// and nil is returned meanwhile; so it is once the library has closed. It puts away a question shown for the
    /// image's text before, and stands in for a request for it still reading what the store kept.
    @discardableResult
    func extractText(from source: ContentRef, keepingLineBreaks: Bool,
                     using engine: (any TextRecognitionEngine)? = nil) -> GenerationJob? {
        let key = Self.key(for: source, operation: .extractText)
        // One its provider asked to wait for isn't sent, and leaves what is under way for the item (`endWaiting`).
        if let engine, let wait = waitingFailure(for: source, operation: .extractText,
                                                 sendingTo: Self.providers(of: engine)) {
            endWaiting(DerivedTextRequest(source: source, operation: .extractText, keepsLineBreaks: keepingLineBreaks),
                       wait, engine: engine)
            return nil
        }
        putAwayQuestion(key)
        waiting[key] = nil
        return startExtraction(source, keepingLineBreaks: keepingLineBreaks, using: engine)
    }

    /// `engine` is the one a person chose, nil for this Mac's: nothing made in the background is given one. One that
    /// sends the image to a cloud model starts once the person agrees (`ask`), unless they were `asked` already, and
    /// nil is returned meanwhile. `unshown` keeps what it makes without the item showing it, or asking for it again
    /// when it gives way, and hears how it ended, once, however it ended.
    @discardableResult
    private func startExtraction(_ source: ContentRef, keepingLineBreaks: Bool,
                                 using engine: (any TextRecognitionEngine)? = nil, priority: JobPriority = .user,
                                 asked: SendConsent.AskedUnder? = nil, unshown: Unshown? = nil) -> GenerationJob? {
        guard !isClosed else { return nil }
        let request = DerivedTextRequest(source: source, operation: .extractText, keepsLineBreaks: keepingLineBreaks)
        if let refused = engine as? RefusedEngine {
            startFailing(request, with: refused.reason)
            return nil
        }
        if let engine, let wait = waitingFailure(for: source, operation: .extractText,
                                                 sendingTo: Self.providers(of: engine)) {
            endWaiting(request, wait, engine: engine)
            return nil
        }
        if asked == nil, asks(before: engine ?? recognizer, tier: (engine ?? recognizer).tier) {
            assert(unshown == nil, "Only what a person asks for goes to a cloud model")
            let chosen = engine ?? recognizer
            let name = Self.name(of: chosen, tier: chosen.tier)
            ask(about: .image, of: source, shownFor: Self.key(for: source, operation: .extractText), to: chosen,
                then: { [weak self] _, decided in
                    self?.startExtraction(source, keepingLineBreaks: keepingLineBreaks, using: engine,
                                          priority: priority, asked: decided)
                }, failing: { [weak self] in self?.startFailing(request, with: $0, to: name) })
            return nil
        }
        let engine = engine ?? recognizer
        // An image just copied is read scaled down; the card a column shows, and what a person asks for, whole.
        let image = priority == .automatic ? backgroundImage : image
        let generation = checked(engine.recognizeText(in: { try await image(source) },
                                                      keepingLineBreaks: keepingLineBreaks), to: engine, under: asked)
        var options = GenerationJob.Options()
        // This Mac's recognition sends its text only once it has read the whole image, and its first run loads a
        // model; a cloud model is given as long.
        options.firstTextTimeout = .seconds(90)
        // This Mac's sends three events, so each can go out as it comes rather than on a timer; a cloud model's text
        // streams in, and goes out as other streamed text does.
        if engine.tier == .onThisMac { options.publishInterval = .zero }
        let key = Self.key(for: source, operation: .extractText)
        // One made in the background that gave way to something that goes ahead of it is asked for again, behind it,
        // unless something was asked for or made of the image meanwhile, Extract text automatically was turned off, or
        // it was for a card that was left.
        let round = extractionRound
        let again: (() -> Void)? = priority < .user && unshown == nil ? { [weak self] in
            guard let self, !isClosed, round == extractionRound, job(for: source, operation: .extractText) == nil,
                  !isAskedFor(key), !hasMade(source, key), priority == .automatic || viewed.contains(key) else {
                return
            }
            startExtraction(source, keepingLineBreaks: keepingLineBreaks, priority: priority)
        } : nil
        return start(request, lane: engine.tier.lane, priority: priority, options: options, generation: generation,
                     engine: Self.name(of: engine, tier: engine.tier), again: again, unshown: unshown)
    }

    /// Recognizes the text in an image item unless something was made of it: a job is under way, one in this session
    /// ended with text or with none, or the store kept text from before, or that the image has none, which is read
    /// first. A failure is tried again, unless it left what the store kept. Asked again while the store is read, it
    /// starts nothing more, in the layout asked for last. What the store kept shows where nothing of the image shows
    /// yet, as when Recognize Existing Images… kept it. What it starts uses `engine`, as a person chose it, or else
    /// this Mac's. A question shown for the image's text before is put away.
    func extractTextUnlessMade(from source: ContentRef, keepingLineBreaks: Bool,
                               using engine: (any TextRecognitionEngine)? = nil) {
        putAwayQuestion(Self.key(for: source, operation: .extractText))
        startUnlessMade(source, operation: .extractText,
                        asked: .extractText(keepingLineBreaks: keepingLineBreaks, using: engine))
    }

    /// Translates an item's text into `target` unless something was made of it, as `extractTextUnlessMade` recognizes
    /// an image's text: a translation kept from before shows as it is, in whatever language it is in. A question shown
    /// for the item's translation before is put away.
    func translateUnlessMade(_ source: ContentRef, to target: Locale.Language,
                             using engine: (any TranslationEngine)? = nil) {
        putAwayQuestion(Self.key(for: source, operation: .translate))
        startUnlessMade(source, operation: .translate, asked: .translate(to: target, using: engine))
    }

    /// Translates the text in an image into `target` unless something was made of it, as `translateUnlessMade` does a
    /// text's: a translation kept from before shows as it is. Without one, it translates the text recognized in the
    /// image, as `translateText(inImage:to:keepingLineBreaks:recognizingWith:translatingWith:)` does. A question shown
    /// for the image's translation before is put away.
    func translateImageUnlessMade(_ source: ContentRef, to target: Locale.Language, keepingLineBreaks: Bool,
                                  recognizingWith chosenRecognizer: (any TextRecognitionEngine)? = nil,
                                  translatingWith chosenTranslator: (any TranslationEngine)? = nil) {
        putAwayQuestion(Self.key(for: source, operation: .translate))
        startUnlessMade(source, operation: .translate,
                        asked: .translateImage(to: target, keepingLineBreaks: keepingLineBreaks,
                                               recognizingWith: chosenRecognizer, translatingWith: chosenTranslator))
    }

    /// Translates the text of an item just copied in the background, as Translate automatically does: on this Mac only,
    /// into the language fixed in Settings, else the one last used, as quick access would make one. Only text in another
    /// language, of no more than `automaticLength` characters, whose main language this Mac translates from without a
    /// download is translated, and never in place of anything asked for, made, kept from before in whatever language, or
    /// under way. It gives way to every job a person asks for, and nothing is said of it while it runs, or if it ends with
    /// nothing to keep; once made, the translation is kept as any is.
    /// `whileViewed` makes it for the card the translation column shows, until `stopTranslationWhileViewed` says the
    /// card was left, ahead of what is made for copies.
    func translateAutomatically(_ source: ContentRef, fixed: String?, lastUsed: String?, whileViewed: Bool = false) {
        let key = Self.key(for: source, operation: .translate)
        // Copied text never leaves this Mac to be translated.
        guard !isClosed, translator.tier == .onThisMac, job(for: source, operation: .translate) == nil,
              !isAskedFor(key), checking[key] == nil, !hasMade(source, key) else { return }
        // A card whose translation a person asked for and saw fail keeps saying why.
        if whileViewed, outcomes[key]?.source == source { return }
        if whileViewed { viewed.insert(key) }
        let text = text
        let translator = translator
        let preferredLanguages = preferredLanguages
        let token = UUID()
        let check = Task { [weak self] in
            defer { if self?.checking[key]?.token == token { self?.checking[key] = nil } }
            // What was kept is read first; while the store can't say, nothing is translated.
            guard let store = self?.store else { return }
            let kept: DerivedText?
            do { kept = try await store.result(for: source, operation: .translate) } catch { return }
            guard kept == nil else { return }
            let offered = await translator.supportedLanguages()
            let target = TranslationTargets.target(fixed: fixed, lastUsed: lastUsed, preferred: preferredLanguages(),
                                                   offered: offered)
            guard let body = try? await text(source) else { return }
            // A long text is measured, and its language told, away from the main actor, and no longer once nobody waits.
            let telling = Task.detached(priority: .utility) { () -> Locale.Language? in
                guard body.count <= Self.automaticLength else { return nil }
                return TranslationSource.mainLanguage(of: body, supported: offered)
            }
            let told = await withTaskCancellationHandler { await telling.value } onCancel: { telling.cancel() }
            guard let language = told, !language.isSameLanguage(as: target),
                  await translator.status(of: TranslationPair(source: language, target: target)) == .installed,
                  let self, !Task.isCancelled, !isClosed, job(for: source, operation: .translate) == nil,
                  !isAskedFor(key), !hasMade(source, key), !whileViewed || viewed.contains(key) else { return }
            startTranslation(source, text: body, to: target, priority: whileViewed ? .viewed : .automatic)
        }
        checking[key] = Check(token: token, whileViewed: whileViewed, task: check)
    }

    /// Stops what Translate automatically makes for the card the translation column shows, once the card is left, the
    /// column closes or the panel does: it keeps nothing and says nothing. A translation made for a copy, or one the
    /// person asked for, goes on.
    func stopTranslationWhileViewed(_ source: ContentRef) {
        stopWhileViewed(source, operation: .translate)
    }

    /// Stops what Extract text automatically recognizes for the card the text column shows, as
    /// `stopTranslationWhileViewed` does a translation: it keeps nothing and says nothing. A recognition made for a
    /// copy, or one the person asked for, goes on.
    func stopExtractionWhileViewed(_ source: ContentRef) {
        stopWhileViewed(source, operation: .extractText)
    }

    private func stopWhileViewed(_ source: ContentRef, operation: DerivedTextOperation) {
        let key = Self.key(for: source, operation: operation)
        guard viewed.remove(key) != nil else { return }
        // What is still checked for the card stops being checked; what is checked for a copy of it goes on.
        if checking[key]?.whileViewed == true { checking.removeValue(forKey: key)?.task.cancel() }
        guard let job = job(for: source, operation: operation), job.priority == .viewed else { return }
        job.stop(.superseded)
    }

    /// The longest text Translate automatically translates, in characters.
    nonisolated static let automaticLength = 5_000

    /// How many pixels an image recognized in the background is read at, at most: a larger one is scaled down to about
    /// this many first, unless it is long (`backgroundPixelLimit`).
    nonisolated static let backgroundPixelCount = 16_000_000

    /// How many pixels an image recognized in the background is read at, at most, or nil to read it at its own size: an
    /// image is scaled down to about `backgroundPixelCount` first, but a long one, more than twice as tall as it is
    /// wide, as a long screenshot is, keeps its size, as it is read in strips so that its small text is found.
    nonisolated static func backgroundPixelLimit(for size: CGSize) -> Int? {
        size.height > 2 * size.width ? nil : backgroundPixelCount
    }

    /// Recognizes the text in an image just copied in the background, as Extract text automatically does: on this Mac
    /// only, in the layout given, and never in place of anything asked for, made, kept from before, or under way. It
    /// gives way to every job a person asks for, and nothing is said of it while it runs, or if it ends with nothing
    /// to keep; once made, the text is kept as any is, and so is finding none, which nothing reads again in the
    /// background. `stopAutomaticExtraction` stops it.
    /// `whileViewed` recognizes it for the card the text column shows, until `stopExtractionWhileViewed` says the card
    /// was left: ahead of what is made for copies, from the whole image, in place of what Recognize Existing Images…
    /// reads of it, and the column says when there is no text; what the store kept since the column read it shows. A
    /// card whose text a person asked for and saw fail keeps saying why.
    func extractAutomatically(_ source: ContentRef, keepingLineBreaks: Bool, whileViewed: Bool = false) {
        let key = Self.key(for: source, operation: .extractText)
        // An image copied never leaves this Mac to be read.
        guard !isClosed, recognizer.tier == .onThisMac, isFree(source, key, forTheViewedCard: whileViewed),
              !isAskedFor(key), checking[key] == nil, !hasMade(source, key) else { return }
        if whileViewed {
            guard outcomes[key]?.source != source else { return }
            viewed.insert(key)
        }
        let token = UUID()
        let check = Task { [weak self] in
            defer { if self?.checking[key]?.token == token { self?.checking[key] = nil } }
            // What was kept is read first, once a save under way for the image has landed, as that the image has no
            // text may be; while the store can't say, nothing is recognized.
            await self?.saves[key]?.task.value
            guard let store = self?.store else { return }
            let kept: DerivedText?
            do { kept = try await store.result(for: source, operation: .extractText) } catch { return }
            guard let self, !Task.isCancelled, !isClosed, isFree(source, key, forTheViewedCard: whileViewed),
                  !isAskedFor(key), !hasMade(source, key), !whileViewed || viewed.contains(key) else { return }
            if let kept {
                // The card shows what was kept since its column read the store, as Recognize Existing Images… keeps
                // text without showing it.
                if whileViewed { showKept(kept, of: source, key: key) }
                return
            }
            startExtraction(source, keepingLineBreaks: keepingLineBreaks, priority: whileViewed ? .viewed : .automatic)
        }
        checking[key] = Check(token: token, whileViewed: whileViewed, task: check)
    }

    /// Reads the text in an image already in the library, for Recognize Existing Images…, and says how that ended. It is
    /// read as a new copy is: in the background, on this Mac only, scaled down as copies are, and in place of nothing
    /// asked for, under way, or made or kept of the image, which is done already. It gives way to every job a person
    /// asks for and to what is made for the card a result column shows, which takes it over, and isn't asked for again
    /// here then: the run reads it again. Turning Extract text automatically off leaves it, and
    /// `stopReadingExistingImages` stops it. What it makes is kept without being shown, and it is done once that is
    /// kept; what the store doesn't take is left for another run.
    func readExistingImage(_ source: ContentRef, keepingLineBreaks: Bool) async -> ExistingImageReading {
        let key = Self.key(for: source, operation: .extractText)
        // An image never leaves this Mac to be read in the background.
        guard !isClosed, recognizer.tier == .onThisMac else { return .unavailable }
        guard job(for: source, operation: .extractText) == nil, !isAskedFor(key), checking[key] == nil,
              !hasMade(source, key) else { return .done }
        let round = existingRound
        // What was kept is read first, once a save under way for the image has landed; a store that can't say ends the
        // run.
        await saves[key]?.task.value
        let kept: DerivedText?
        do { kept = try await store.result(for: source, operation: .extractText) } catch { return .unavailable }
        guard !isClosed else { return .unavailable }
        // Stopped meanwhile, it starts nothing; and what started meanwhile goes on.
        guard round == existingRound, !Task.isCancelled else { return .stopped }
        guard kept == nil, job(for: source, operation: .extractText) == nil, !isAskedFor(key), checking[key] == nil,
              !hasMade(source, key) else { return .done }
        var started: GenerationJob?
        let (snapshot, save) = await withCheckedContinuation {
            (continuation: CheckedContinuation<(GenerationSnapshot, Task<Bool, Never>?), Never>) in
            started = startExtraction(source, keepingLineBreaks: keepingLineBreaks, priority: .automatic) {
                continuation.resume(returning: ($0, $1))
            }
            if let started {
                existing[key] = started
            } else {
                continuation.resume(returning: (GenerationSnapshot(phase: .stopped(.shutdown)), nil))
            }
        }
        if let started, existing[key] === started { existing[key] = nil }
        switch snapshot.phase {
        case .finished(.completed), .finished(.truncated):
            // Done once what it made is kept. Without a save the library is closing, or another job took the image
            // over, which makes it.
            guard let save else { return isClosed ? .unavailable : .done }
            return await save.value ? .done : .failed
        case .stopped(.yielded): return .gaveWay
        case .stopped(.shutdown): return .unavailable
        case .failed, .finished(.refused): return .failed
        case .stopped, .queued, .waiting, .streaming: return .stopped
        }
    }

    /// Stops what Recognize Existing Images… is reading, and a reading still waiting on the store. It keeps nothing and
    /// says nothing.
    func stopReadingExistingImages() {
        existingRound += 1
        for job in existing.values { job.stop(.superseded) }
    }

    /// Stops everything Extract text automatically started, as it is turned off: what is still checked, waits or runs,
    /// for copies and for the card the text column shows. It keeps nothing and says nothing, and nothing of it is asked
    /// for again. What a person asked for goes on.
    func stopAutomaticExtraction() {
        extractionRound += 1
        let action = DerivedTextOperation.extractText.rawValue
        for key in Array(checking.keys) where key.action == action { checking.removeValue(forKey: key)?.task.cancel() }
        for (key, job) in jobs.jobs where key.action == action && job.priority < .user && existing[key] !== job {
            job.stop(.superseded)
        }
    }

    /// Translates the text in an image into `target`: the text recognized in this session, or else kept from before,
    /// and otherwise the text a recognition finds first, in this layout. A recognition under way is waited for. The
    /// translation starts in place of any under way for the image. An image with no text in it, or whose recognition
    /// fails, is said to be so as how its translation ended. Each step uses the engine a person chose for it, or else
    /// this Mac's: the recognition it starts uses `chosenRecognizer`, and the translation `chosenTranslator`. A
    /// recognition a person asked for that is under way is waited for, whatever engine reads the image. When a cloud
    /// model is to read the image and the translator is a cloud model that reads images, the image's text is read and
    /// translated in one request to the translator instead, and kept as the image's text too. A translator the request
    /// can't go to (`RefusedEngine`) ends it at once, without reading the image. A question shown for the image's
    /// translation before is put away, and a request for it still reading what the store kept is stood in for.
    func translateText(inImage source: ContentRef, to target: Locale.Language, keepingLineBreaks: Bool,
                       recognizingWith chosenRecognizer: (any TextRecognitionEngine)? = nil,
                       translatingWith chosenTranslator: (any TranslationEngine)? = nil) {
        guard !isClosed else { return }
        let known = textInImage(source)
        // One its translator's provider asked to wait for, into this language, isn't sent, and leaves what is under
        // way for the image (`endWaiting`): an image known to have no text has nothing to translate, whatever the
        // engine.
        let hasNoText = if case .none = known { true } else { false }
        if !hasNoText, let chosenTranslator,
           let wait = waitingFailure(for: source, operation: .translate, sendingTo: Self.providers(of: chosenTranslator),
                                     into: target) {
            let request = DerivedTextRequest(source: source, operation: .translate,
                                             targetLanguage: target.translationCode)
            return endWaiting(request, wait, engine: chosenTranslator)
        }
        let key = Self.key(for: source, operation: .translate)
        putAwayQuestion(key)
        waiting[key] = nil
        let textKey = Self.key(for: source, operation: .extractText)
        let current = afterText.removeValue(forKey: textKey)
        // A translation that can't go doesn't wait for the image's text to be read; an image known to have none has
        // nothing to translate, whatever the engine.
        if let refused = chosenTranslator as? RefusedEngine {
            if case .none = known {
                return endTranslationWithoutText(.noText, of: source, into: target, readBy: readerName(of: source))
            }
            let request = DerivedTextRequest(source: source, operation: .translate,
                                             targetLanguage: target.translationCode)
            return startFailing(request, with: refused.reason)
        }
        switch known {
        case .text(let text): startTranslation(source, text: text, to: target, using: chosenTranslator)
        case .none: endTranslationWithoutText(.noText, of: source, into: target, readBy: readerName(of: source))
        case .underWay:
            // A request reading and translating the image into this language goes on as it is.
            if let current, current.source == source, current.sameRequest != nil, current.target == target {
                afterText[textKey] = current
            } else {
                afterText[textKey] = (source, target, chosenTranslator, nil)
            }
        case .unknown:
            waiting[key] = (source, .translateImage(to: target, keepingLineBreaks: keepingLineBreaks,
                                                    recognizingWith: chosenRecognizer,
                                                    translatingWith: chosenTranslator))
            Task { [weak self] in
                let kept = await self?.savedResult(for: source, operation: .extractText)
                // Stopped meanwhile, or asked for again for other content, it starts nothing.
                guard let self, let request = waiting[key], request.source == source else { return }
                waiting[key] = nil
                // Asked for again meanwhile, it translates into the language asked for last, with the engines asked
                // for last.
                var target = target
                var keepsLineBreaks = keepingLineBreaks
                var chosenRecognizer = chosenRecognizer
                var chosenTranslator = chosenTranslator
                switch request.asked {
                case .translateImage(let asked, let layout, let askedRecognizer, let askedTranslator):
                    (target, keepsLineBreaks) = (asked, layout)
                    (chosenRecognizer, chosenTranslator) = (askedRecognizer, askedTranslator)
                case .translate(let asked, let askedTranslator):
                    (target, chosenTranslator) = (asked, askedTranslator)
                case .extractText:
                    break
                }
                guard job(for: source, operation: .translate) == nil else { return }
                switch textInImage(source) {
                case .text(let text): startTranslation(source, text: text, to: target, using: chosenTranslator)
                case .none: endTranslationWithoutText(.noText, of: source, into: target, readBy: readerName(of: source))
                case .underWay: afterText[textKey] = (source, target, chosenTranslator, nil)
                case .unknown:
                    // Text kept from before is translated as it is, and an image kept as having none has nothing to
                    // translate; without either, the image is recognized first.
                    if let kept, kept.text.isEmpty {
                        endTranslationWithoutText(.noText, of: source, into: target, readBy: kept.engine)
                    } else if let kept {
                        startTranslation(source, text: kept.text, to: target, using: chosenTranslator)
                    } else {
                        let engine = Self.readingAndTranslating(with: chosenRecognizer, chosenTranslator)
                        let reading = engine.map { Self.providers(of: $0) } ?? Self.providers(of: chosenRecognizer)
                        if var failure = waitingFailure(for: source, operation: .extractText, sendingTo: reading) {
                            // The provider that turned reading the image away isn't asked to read it again before the
                            // time it said: the translation ends as reading it did, and counts down too, without the
                            // wait the provider asked for then, which has gone on since.
                            failure.message = failure.shownMessage
                            endTranslationWithoutText(.failed(failure), of: source, into: target,
                                                      readBy: readerName(of: source))
                        } else if let engine {
                            startImageTranslation(source, to: target, keepingLineBreaks: keepsLineBreaks, using: engine)
                        } else {
                            afterText[textKey] = (source, target, chosenTranslator, nil)
                            extractText(from: source, keepingLineBreaks: keepsLineBreaks, using: chosenRecognizer)
                        }
                    }
                }
            }
        }
    }

    /// The engine that reads the text in an image and translates it in one request: the translator a person chose, when
    /// they chose a cloud model to read the image too, and the translator is a cloud model known to read images. Nil to
    /// read the image first, then translate its text. `RequestDestination` names these routes, and Settings' example
    /// request shows them (`PromptsEditor.imageTranslationExample`): a change here is a change there.
    private static func readingAndTranslating(with recognizer: (any TextRecognitionEngine)?,
                                              _ translator: (any TranslationEngine)?) -> (any ImageTranslationEngine)? {
        // A recognizer the request can't go to stands for the cloud model a person chose to read the image: the image
        // goes to the translator's provider instead, which is asked about, and the refused one gets nothing.
        guard recognizer?.tier == .cloud, let engine = translator as? any ImageTranslationEngine, engine.tier == .cloud,
              engine.readsImages else { return nil }
        return engine
    }

    /// Reads the text in an image and translates it into `target` in one request to `engine`, as the image's
    /// recognition, in place of any under way for it. Its translation waits for it to end, as one of a recognition's
    /// text does, and is the request's own: kept as any is, unless another was asked for meanwhile, when the text read
    /// is translated as a recognition's is.
    private func startImageTranslation(_ source: ContentRef, to target: Locale.Language, keepingLineBreaks: Bool,
                                       using engine: any ImageTranslationEngine,
                                       asked: SendConsent.AskedUnder? = nil) {
        guard !isClosed else { return }
        // Its provider may have asked meanwhile to wait before reading the image or translating it into this language:
        // nothing is sent, and the translation says why.
        let providers = Self.providers(of: engine)
        if var wait = Self.latest([waitingFailure(for: source, operation: .translate, sendingTo: providers, into: target),
                                   waitingFailure(for: source, operation: .extractText, sendingTo: providers)]
            .compactMap { $0 }) {
            wait.message = wait.shownMessage
            return endTranslationWithoutText(.failed(wait), of: source, into: target,
                                             readBy: Self.name(of: engine, tier: engine.tier))
        }
        // The image goes to the translator's model, which is asked about where the translation was asked for.
        if asked == nil, asks(before: engine, tier: engine.tier) {
            ask(about: .image, of: source, shownFor: Self.key(for: source, operation: .translate), to: engine,
                then: { [weak self] _, decided in
                    self?.startImageTranslation(source, to: target, keepingLineBreaks: keepingLineBreaks,
                                                using: engine, asked: decided)
                }, failing: { [weak self] in
                    self?.endTranslationWithoutText(.failed($0), of: source, into: target,
                                                    readBy: Self.name(of: engine, tier: engine.tier))
                })
            return
        }
        // It reads the image as its recognition: a question shown for that is put away.
        putAwayQuestion(Self.key(for: source, operation: .extractText))
        let image = image
        let generation = checked(engine.translateImage({ try await image(source) }, to: target,
                                                       keepingLineBreaks: keepingLineBreaks), to: engine, under: asked)
        let request = DerivedTextRequest(source: source, operation: .extractText, keepsLineBreaks: keepingLineBreaks)
        var options = GenerationJob.Options()
        // The text is the recognition's own; a response whose parts can't be told apart is all translation.
        options.taggedChannels = StreamAccumulator.TaggedChannels(
            [PromptTask.imageTextTag: .main, PromptTask.translationTag: .translation], fallback: .translation)
        // The model reads the whole image before it writes, as a recognition does.
        options.firstTextTimeout = .seconds(90)
        options.idleTimeout = .seconds(90)
        let token = UUID()
        start(request, lane: engine.tier.lane, options: options, generation: generation, token: token,
              engine: Self.name(of: engine, tier: engine.tier),
              ending: { [weak self] in self?.endImageTranslation($0, of: request, token: token) })
        afterText[Self.key(for: source, operation: .extractText)] = (source, target, engine, token)
    }

    /// How a request that read the text in an image and translated it ended.
    /// - The text ends as a recognition's does, and is whole once its tag closed, however the rest ended. Nothing is
    ///   kept as the image's text when the request read none and still translated, or read none it could tell apart.
    /// - The request's own translation is kept as any is, and is whole once its tag closed. When it isn't whole, or
    ///   none came, a whole text is translated as a recognition's is, unless the model declined.
    /// - Another translation asked for meanwhile waits for the text, as it would for a recognition's.
    /// - A person who stopped the request stopped all that waited for it.
    private func endImageTranslation(_ snapshot: GenerationSnapshot, of request: DerivedTextRequest, token: UUID) {
        guard !isClosed else { return }
        let source = request.source
        let textKey = Self.key(for: source, operation: .extractText)
        // Another reading of the image took over: a translation this request was to make waits for its text.
        guard latest[textKey]?.token == token else { return }
        let asked = afterText[textKey].flatMap { $0.source == source ? $0 : nil }
        let isOwn = asked?.sameRequest == token
        let isStopped = snapshot.phase == .stopped(.person)
        if isOwn || isStopped { afterText[textKey] = nil }
        let text = snapshot.text()
        // What came outside the tags of a response that read the text is no translation.
        let translation = snapshot.separationFailed && !text.isEmpty ? "" : snapshot.text(.translation)
        let isTextWhole = snapshot.closedChannels.contains(.main) || snapshot.phase == .finished(.completed)
        if text.isEmpty, snapshot.separationFailed || !translation.isEmpty {
            latest[textKey] = nil
            if let asked, !isOwn, !isStopped {
                afterText[textKey] = nil
                endTranslationWithoutText(.failed(Self.textNotToldApart), of: source, into: asked.target,
                                          readBy: snapshot.info?.engine ?? engineNames[token])
            }
        } else {
            end(GenerationSnapshot(phase: isTextWhole ? .finished(.completed) : snapshot.phase, info: snapshot.info,
                                   texts: [.main: text]),
                of: request, key: textKey, token: token, priority: .user, again: nil)
        }
        guard isOwn, !isStopped, let asked, !isClosed else { return }
        let isTranslationWhole = snapshot.closedChannels.contains(.translation)
            || snapshot.phase == .finished(.completed)
        if !text.isEmpty, isTextWhole, translation.isEmpty || !isTranslationWhole,
           snapshot.phase != .finished(.refused) {
            follow(GenerationSnapshot(phase: .finished(.completed), texts: [.main: text]), of: source,
                   into: asked.target, using: asked.translator, readBy: snapshot.info?.engine ?? engineNames[token])
            return
        }
        let key = Self.key(for: source, operation: .translate)
        // A translation asked for meanwhile is made, or under way; one still reading the store finds this one made.
        guard jobs.job(for: key) == nil else { return }
        let translated = DerivedTextRequest(source: source, operation: .translate,
                                            targetLanguage: asked.target.translationCode)
        let translationToken = UUID()
        latest[key] = (translationToken, translated)
        engineNames[translationToken] = snapshot.info?.engine ?? engineNames[token]
        defer { engineNames[translationToken] = nil }
        end(GenerationSnapshot(phase: isTranslationWhole ? .finished(.completed) : snapshot.phase, info: snapshot.info,
                               texts: [.main: translation], usage: snapshot.usage),
            of: translated, key: key, token: translationToken, priority: .user, again: nil)
    }

    /// Why a translation asked for while a request read the text in an image wasn't made, when the request translated
    /// the text without saying what it was.
    private static let textNotToldApart = GenerationError(
        kind: .streamInterrupted, message: "The text in this image couldn't be told apart from its translation.")

    /// Whether a translation of exactly this content of an image waits for its text to be recognized, and into what
    /// language; nil when none does.
    func translationWaitingForText(_ source: ContentRef) -> Locale.Language? {
        guard let waiting = afterText[Self.key(for: source, operation: .extractText)], waiting.source == source else {
            return nil
        }
        return waiting.target
    }

    private func textInImage(_ source: ContentRef) -> TextInImage {
        // One made in the background isn't waited for: the person's translation asks for it as theirs.
        if job(for: source, operation: .extractText)?.priority == .user { return .underWay }
        switch outcome(for: source, operation: .extractText) {
        case .saving(let text, _, _)?, .notSaved(let text, _, _)?: return .text(text)
        case .saved(let result)?: return result.text.isEmpty ? .none : .text(result.text)
        case .noText?: return .none
        case .failed?, nil: return .unknown
        }
    }

    /// A recognition that a translation of the image's text waited for ended: what it found is translated, with
    /// `chosenTranslator` when a person chose one. One that found nothing, or failed, says so as how the translation
    /// ended, as `reader`'s, the engine that read the image; one stopped or replaced starts no translation.
    private func follow(_ snapshot: GenerationSnapshot, of source: ContentRef, into target: Locale.Language,
                        using chosenTranslator: (any TranslationEngine)?, readBy reader: String?) {
        switch snapshot.phase {
        case .finished(.completed) where !snapshot.hasText:
            endTranslationWithoutText(.noText, of: source, into: target, readBy: reader)
        case .finished(.completed), .finished(.truncated):
            startTranslation(source, text: snapshot.text(), to: target, using: chosenTranslator)
        case .failed(let error):
            endTranslationWithoutText(.failed(error), of: source, into: target, readBy: reader)
        case .finished(.refused):
            endTranslationWithoutText(.failed(Self.declined(.extractText, by: reader)), of: source, into: target,
                                      readBy: reader)
        case .stopped, .queued, .waiting, .streaming:
            break
        }
    }

    /// Ends a translation of the text in an image that didn't start, as a job's ending would: there is nothing in the
    /// image to translate, or why its text couldn't be recognized. A failure leaves what was made of this content
    /// before, and says why. `reader` is what read the image, or tried to, or was to, as people see the engine: the
    /// ending is said to be its.
    private func endTranslationWithoutText(_ outcome: Outcome, of source: ContentRef, into target: Locale.Language,
                                           readBy reader: String?) {
        let key = Self.key(for: source, operation: .translate)
        let token = UUID()
        let request = DerivedTextRequest(source: source, operation: .translate, targetLanguage: target.translationCode)
        lastEnded[key] = token
        let outcome = stamped(outcome)
        if case .failed(let error) = outcome, hasMade(source, key) {
            outcomes[key]?.failure = (error, token, request)
        } else {
            show(outcome, for: key, request: request, token: token, engine: reader)
        }
    }

    /// What found no text in exactly this image, as people see the engine: what made the ending its text shows.
    private func readerName(of source: ContentRef) -> String? {
        shownEngine(for: source, key: Self.key(for: source, operation: .extractText))
    }

    private func startUnlessMade(_ source: ContentRef, operation: DerivedTextOperation, asked: Asked) {
        let key = Self.key(for: source, operation: operation)
        // A job made in the background gives way to the same one asked for, which goes ahead of it.
        guard !isClosed, Self.givesWay(job(for: source, operation: operation)) else { return }
        // A request the provider turned away for too many requests isn't sent to it again before the time it asked to
        // wait, however the item is asked for: the item shows why, and how long is left, unless something was made of
        // it. One to another engine, or into another language, goes; so does one asked for before, which waits on the
        // store.
        if let wait = waitingFailure(asked, for: source) {
            if !hasMade(source, key) { endWaiting(asked, for: source, wait) }
            return
        }
        if waiting[key]?.source == source {
            waiting[key] = (source, asked)
            return
        }
        guard !hasMade(source, key) else { return }
        waiting[key] = (source, asked)
        Task { [weak self] in
            let kept = await self?.savedResult(for: source, operation: operation)
            // Stopped meanwhile, or asked for again for other content, it starts nothing.
            guard let self, let request = waiting[key], request.source == source else { return }
            waiting[key] = nil
            // Meanwhile a job may have been asked for, and may have made something.
            guard Self.givesWay(job(for: source, operation: operation)), !hasMade(source, key) else { return }
            if let kept {
                // Text kept without being shown, as Recognize Existing Images… keeps it, shows now.
                if operation == .extractText { showKept(kept, of: source, key: key) }
                return
            }
            switch request.asked {
            case .extractText(let keepsLineBreaks, let engine):
                extractText(from: source, keepingLineBreaks: keepsLineBreaks, using: engine)
            case .translate(let target, let engine): translate(source, to: target, using: engine)
            case .translateImage(let target, let keepsLineBreaks, let chosenRecognizer, let chosenTranslator):
                translateText(inImage: source, to: target, keepingLineBreaks: keepsLineBreaks,
                              recognizingWith: chosenRecognizer, translatingWith: chosenTranslator)
            }
        }
    }

    /// Starts translating an item's text into `target`, in place of any translation under way for it: from `language`
    /// when a person chose it, which the result keeps, or else from the languages detected in the text; with `engine`,
    /// as a person chose it, or else this Mac's. A cloud model is sent the text once the person agrees
    /// (`question(for:operation:)`), and nil is returned meanwhile; so it is once the library has closed. It puts away
    /// a question shown for the item's translation before, and stands in for a request for it still reading what the
    /// store kept.
    @discardableResult
    func translate(_ source: ContentRef, from language: Locale.Language? = nil, to target: Locale.Language,
                   using engine: (any TranslationEngine)? = nil) -> GenerationJob? {
        let key = Self.key(for: source, operation: .translate)
        // One its provider asked to wait for isn't sent, and leaves what is under way for the item (`endWaiting`).
        if let engine, let wait = waitingFailure(for: source, operation: .translate,
                                                 sendingTo: Self.providers(of: engine), into: target) {
            endWaiting(DerivedTextRequest(source: source, operation: .translate,
                                          sourceLanguage: language?.translationCode,
                                          targetLanguage: target.translationCode), wait, engine: engine)
            return nil
        }
        putAwayQuestion(key)
        waiting[key] = nil
        return startTranslation(source, text: nil, from: language, to: target, using: engine)
    }

    /// Starts translating `given` text of an item, or the item's own text without it, with `engine`, the one a person
    /// chose, or nil for this Mac's: nothing made in the background is given one. One that sends the text to a cloud
    /// model starts once the person agrees (`ask`), with the text they were asked about, unless they were `asked`
    /// already, and nil is returned meanwhile.
    @discardableResult
    private func startTranslation(_ source: ContentRef, text given: String?, from language: Locale.Language? = nil,
                                  to target: Locale.Language, using engine: (any TranslationEngine)? = nil,
                                  priority: JobPriority = .user,
                                  asked: SendConsent.AskedUnder? = nil) -> GenerationJob? {
        guard !isClosed else { return nil }
        let request = DerivedTextRequest(source: source, operation: .translate,
                                         sourceLanguage: language?.translationCode,
                                         targetLanguage: target.translationCode)
        if let refused = engine as? RefusedEngine {
            startFailing(request, with: refused.reason)
            return nil
        }
        if let engine, let wait = waitingFailure(for: source, operation: .translate,
                                                 sendingTo: Self.providers(of: engine), into: target) {
            endWaiting(request, wait, engine: engine)
            return nil
        }
        if asked == nil, asks(before: engine ?? translator, tier: (engine ?? translator).tier) {
            let chosen = engine ?? translator
            let name = Self.name(of: chosen, tier: chosen.tier)
            ask(about: .text(given, from: language, into: target), of: source,
                shownFor: Self.key(for: source, operation: .translate), to: chosen,
                then: { [weak self] text, decided in
                    self?.startTranslation(source, text: text, from: language, to: target, using: engine,
                                           priority: priority, asked: decided)
                }, failing: { [weak self] in self?.startFailing(request, with: $0, to: name) })
            return nil
        }
        let engine = engine ?? translator
        let text = text
        let generation = checked(engine.translate({
            if let given { return given }
            return try await text(source)
        }, from: language, to: target), to: engine, under: asked)
        var options = GenerationJob.Options()
        // A first translation loads its languages, and a long paragraph takes some seconds, the first or any other.
        options.firstTextTimeout = .seconds(90)
        options.idleTimeout = .seconds(90)
        let key = Self.key(for: source, operation: .translate)
        // One made in the background that gave way to something that goes ahead of it is asked for again, behind it,
        // unless something was asked for or made of the item meanwhile, or it was for a card that was left.
        let again: (() -> Void)? = priority < .user ? { [weak self] in
            guard let self, !isClosed, job(for: source, operation: .translate) == nil, !isAskedFor(key),
                  !hasMade(source, key), priority == .automatic || viewed.contains(key) else { return }
            startTranslation(source, text: given, from: language, to: target, priority: priority)
        } : nil
        return start(request, lane: engine.tier.lane, priority: priority, options: options, generation: generation,
                     engine: Self.name(of: engine, tier: engine.tier), again: again)
    }

    /// No job, or one made in the background, for a copy or for the card a column shows, which the same job asked for
    /// by a person replaces.
    private static func givesWay(_ job: GenerationJob?) -> Bool {
        job.map { $0.priority < .user } ?? true
    }

    // MARK: Asking before sending

    /// What goes to a cloud model: the image, or text to be translated, given or the item's own.
    private enum Sending {
        case image
        case text(String?, from: Locale.Language?, into: Locale.Language)
    }

    /// What a person is asked before the request for exactly this content goes to a cloud model, while it waits for
    /// their answer: nil once it was answered or put away, or when the provider's key is no longer the one it was asked
    /// under. A translation of the text in an image that waits for its recognition shows the question that asks.
    func question(for source: ContentRef, operation: DerivedTextOperation) -> SendQuestion? {
        guard let key = askingKey(for: source, operation: operation), let asked = asking[key],
              consent?.askedUnder(for: asked.question.provider) == asked.askedUnder else { return nil }
        return asked.question
    }

    /// Answers the question shown for exactly this content. Sending starts the request, with what the person was asked
    /// about, and keeps the answer for its provider and kind of content while its "Don't ask again" is on
    /// (`keepsAnswer(for:operation:)`); nothing is sent once the provider's key is no longer the one it was asked
    /// under. Cancelling starts nothing, nor a translation that waited for the recognition it asked about.
    func answer(for source: ContentRef, operation: DerivedTextOperation, send: Bool) {
        guard let key = askingKey(for: source, operation: operation), let asked = asking.removeValue(forKey: key) else {
            return
        }
        answersNotKept[key] = nil
        guard send else {
            if key.action == DerivedTextOperation.extractText.rawValue, afterText[key]?.source == source {
                afterText[key] = nil
            }
            return
        }
        guard let consent, consent.askedUnder(for: asked.question.provider) == asked.askedUnder else { return }
        if asked.keepsAnswer { consent.keep(asked.question, askedUnder: asked.askedUnder) }
        asked.send()
    }

    /// What makes, or made, what exactly this content shows for `operation`, as people see the engine: the model a
    /// question asks about, the engine of the job under way that its column shows, or of the one whose ending shows.
    /// Nil where nothing in this session did, as for what the store kept from before. A recognition made in the
    /// background for a copy isn't shown until its text is made, so it names nothing.
    func engineName(for source: ContentRef, operation: DerivedTextOperation) -> String? {
        if let key = askingKey(for: source, operation: operation), let asked = asking[key],
           consent?.askedUnder(for: asked.question.provider) == asked.askedUnder {
            return asked.engine
        }
        let key = Self.key(for: source, operation: operation)
        if let job = jobs.job(for: key), operation == .translate || job.priority > .automatic,
           let running = latest[key], running.request.source == source {
            return job.snapshot.info?.engine ?? engineNames[running.token]
        }
        return shownEngine(for: source, key: key)
    }

    /// What made the ending exactly this content shows for `key`, as people see the engine.
    private func shownEngine(for source: ContentRef, key: GenerationKey) -> String? {
        guard let shown = outcomes[key], shown.source == source else { return nil }
        return shown.engine
    }

    /// The engine a translation of the text in exactly this image is to be made with, as people see it, while the
    /// translation waits for the image's text: the one a person chose, or else this Mac's. Nil when none waits.
    func translatorName(waitingFor source: ContentRef) -> String? {
        guard let waiting = afterText[Self.key(for: source, operation: .extractText)], waiting.source == source else {
            return nil
        }
        let engine = waiting.translator ?? translator
        return Self.name(of: engine, tier: engine.tier)
    }

    /// Whether sending the question shown for exactly this content keeps the answer, as its "Don't ask again" says: on
    /// as it is asked, where it offers that, until a person turns it off. Each question has its own.
    func keepsAnswer(for source: ContentRef, operation: DerivedTextOperation) -> Bool {
        guard question(for: source, operation: operation) != nil,
              let key = askingKey(for: source, operation: operation) else { return false }
        return asking[key]?.keepsAnswer ?? false
    }

    /// Turns "Don't ask again" on or off for the question shown for exactly this content, where it offers that.
    func setKeepsAnswer(_ keeps: Bool, for source: ContentRef, operation: DerivedTextOperation) {
        guard let question = question(for: source, operation: operation), question.dontAskAgain != nil,
              let key = askingKey(for: source, operation: operation), let asked = asking[key] else { return }
        asking[key]?.keepsAnswer = keeps
        answersNotKept[key] = keeps ? nil : (asked.source, question.provider, question.content)
    }

    /// Puts away every question waiting for a person's answer, and those being made ready, as cancelling each does:
    /// for a surface that closes with nobody to answer them. Nothing they asked about is sent, nor a request to a cloud
    /// model still reading what the store kept, which would ask next.
    func putAwayQuestions() {
        for (key, asked) in asking where afterText[key]?.source == asked.source {
            afterText[key] = nil
        }
        for (key, prepared) in preparing where afterText[key]?.source == prepared.source {
            afterText[key] = nil
        }
        for (key, request) in waiting where request.asked.sendsToCloud {
            waiting[key] = nil
        }
        for key in Set(asking.keys).union(preparing.keys) {
            putAwayQuestion(key)
        }
        answersNotKept = [:]
    }

    /// The key of the question the column for `operation` shows for exactly this content.
    private func askingKey(for source: ContentRef, operation: DerivedTextOperation) -> GenerationKey? {
        let key = Self.key(for: source, operation: operation)
        if asking[key]?.source == source { return key }
        let textKey = Self.key(for: source, operation: .extractText)
        guard operation == .translate, afterText[textKey]?.source == source, asking[textKey]?.source == source else {
            return nil
        }
        return textKey
    }

    /// Starts a person's request to a cloud model, `engine`, once they agree to send it, as Settings › AI says to ask:
    /// at once when nothing is asked, or when they send it from the question the column for `key` shows; `start` hears
    /// the text they were asked about, and the key the request was decided under. Text is read first, and looked at and
    /// estimated away from the main actor. When what would be asked about can't be had, the text can't be read, the
    /// provider has no key, or nothing can be asked, the request ends with why (`fail`), and nothing goes. Another
    /// question for `key`, a person's request for its item and operation, a stop, or the library closing puts the
    /// question away.
    private func ask(about sending: Sending, of source: ContentRef, shownFor key: GenerationKey, to engine: Any,
                     then start: @escaping (_ text: String?, _ decided: SendConsent.AskedUnder) -> Void,
                     failing fail: @escaping (GenerationError) -> Void) {
        guard let consent else {
            return fail(GenerationError(kind: .engineUnavailable,
                                        message: "Keeptide couldn't ask before sending this, so nothing was sent."))
        }
        guard let engine = engine as? any SendingEngine else {
            assertionFailure("An engine that sends to a cloud model says to which")
            return fail(GenerationError(kind: .engineUnavailable, message: "This engine can't be used."))
        }
        putAwayQuestion(key)
        let token = UUID()
        let read = text
        let task = Task { [weak self] in
            var clip = SentClip.image
            var estimate: CostEstimate?
            var sent: String?
            var unread: (any Error)?
            if case .text(let given, let from, let target) = sending {
                do {
                    let text = if let given { given } else { try await read(source) }
                    (clip, estimate) = await Self.looking(at: text, from: from, into: target, with: engine)
                    sent = text
                } catch {
                    unread = error
                }
            }
            guard let self, preparing[key]?.token == token else { return }
            preparing[key] = nil
            guard !isClosed, !Task.isCancelled else { return }
            if let unread { return fail(CloudEngine.failure(for: unread) as? GenerationError ?? .contentUnavailable) }
            let provider = engine.model.provider
            guard let askedUnder = consent.askedUnder(for: provider) else {
                return fail(ProviderConnections.noKey(for: provider))
            }
            guard let question = consent.question(sending: clip, to: engine.model, estimate: estimate) else {
                return start(sent, askedUnder)
            }
            let declined = answersNotKept[key].map {
                $0.source == source && $0.provider == question.provider && $0.content == question.content
            } ?? false
            asking[key] = Asking(source: source, question: question, askedUnder: askedUnder,
                                 send: { start(sent, askedUnder) },
                                 keepsAnswer: question.dontAskAgain != nil && !declined,
                                 engine: engine.model.displayName)
        }
        preparing[key] = (source, token, task)
    }

    /// `text` as it goes to `engine` to be translated, and what that is likely to cost: worked out away from the main
    /// actor, in time in proportion to the text's length.
    @concurrent
    nonisolated private static func looking(at text: String, from source: Locale.Language?,
                                            into target: Locale.Language,
                                            with engine: any SendingEngine) async -> (SentClip, CostEstimate?) {
        (await SentClip.reading(text), engine.estimate(translating: text, from: source, into: target))
    }

    /// `generation` for a request decided under `decided`, a provider's key: it goes only while that is still the key,
    /// checked as it starts, however long it waited for its turn.
    private func checked(_ generation: any GenerationSource, to engine: Any,
                         under decided: SendConsent.AskedUnder?) -> any GenerationSource {
        guard let decided, consent != nil, let engine = engine as? any SendingEngine else { return generation }
        let provider = engine.model.provider
        return CheckedSource(check: { [weak self] in
            self?.consent?.askedUnder(for: provider) == decided ? nil : ProviderConnections.keyChanged(provider)
        }, source: generation)
    }

    /// Ends `request` at once with `error` as how it failed, without asking any engine for anything or waiting for a
    /// place in a lane: a request that couldn't go to the cloud model it was for, `engine` as people see it, or else
    /// said to be a cloud model's. It stands for the item and operation from now on, as a request that starts does: a
    /// job under way for them stops, and one still reading what the store kept starts nothing.
    private func startFailing(_ request: DerivedTextRequest, with error: GenerationError, to engine: String? = nil) {
        let key = Self.key(for: request.source, operation: request.operation)
        let token = UUID()
        latest[key] = (token, request)
        waiting[key] = nil
        jobs.job(for: key)?.stop(.superseded)
        engineNames[token] = engine ?? GenerationInfo.cloudModel
        defer { engineNames[token] = nil }
        end(GenerationSnapshot(phase: .failed(error)), of: request, key: key, token: token, priority: .user,
            again: nil)
    }

    /// Forgets what this session made of items, once the store let go of every saved result (Settings' Clear Saved
    /// Results…): text made, or found to be none, whether it was saved or not, and what a save under way would show
    /// again if the store didn't take it. A job under way and its save go on, and what they make shows; so do a
    /// question a person is asked, a failure, which shows on its own where it was beside what was made while it is how
    /// the latest job ended, and a provider's wait. What read the store before reads it again (`clearedResults`).
    func forgetSavedResults() {
        for (key, shown) in outcomes where shown.isMade && saves[key]?.token != shown.token {
            // A failure a later job's ending hid since doesn't come back on its own.
            outcomes[key] = shown.failure?.token == lastEnded[key] ? Self.cameTo(nil, for: shown) : nil
        }
        restores = restores.filter { !$0.value.isMade }
        clearedResults += 1
    }

    /// Ends a person's request to `engine`, whose provider asked to wait before it is sent again, as `wait` says: nothing
    /// is sent, however the request was asked for, and the item says why and how long is left, without the wait the
    /// provider asked for then, which has gone on since. Where something is under way for the item, which goes on, or
    /// the item says so already, nothing changes.
    private func endWaiting(_ request: DerivedTextRequest, _ wait: GenerationError, engine: Any) {
        guard !isUnderWay(request.source, operation: request.operation), !showsWait(wait, for: request) else { return }
        var failure = wait
        failure.message = failure.shownMessage
        startFailing(request, with: failure, to: Self.name(of: engine, tier: .cloud))
    }

    /// Ends `asked`, asked for unless made, as `endWaiting` ends a request that waits.
    private func endWaiting(_ asked: Asked, for source: ContentRef, _ wait: GenerationError) {
        switch asked {
        case .extractText(let keepsLineBreaks, let engine?):
            endWaiting(DerivedTextRequest(source: source, operation: .extractText, keepsLineBreaks: keepsLineBreaks),
                       wait, engine: engine)
        case .translate(let target, let engine?), .translateImage(let target, _, _, let engine?):
            endWaiting(DerivedTextRequest(source: source, operation: .translate, targetLanguage: target.translationCode),
                       wait, engine: engine)
        case .extractText, .translate, .translateImage:
            // This Mac's engines never wait.
            break
        }
    }

    /// Whether something is under way for exactly this content's `operation`, which a request that waits leaves as it
    /// is: a job, a request waiting on the store or on a person's answer, or for a translation, the image's text it
    /// waits for. What is under way for the item's earlier content doesn't count.
    private func isUnderWay(_ source: ContentRef, operation: DerivedTextOperation) -> Bool {
        let key = Self.key(for: source, operation: operation)
        if jobs.job(for: key) != nil, latest[key]?.request.source == source { return true }
        if waiting[key]?.source == source || preparing[key]?.source == source || asking[key]?.source == source {
            return true
        }
        return operation == .translate && afterText[Self.key(for: source, operation: .extractText)]?.source == source
    }

    /// Whether exactly this content shows `wait` as how its latest request failed, for a request into the same
    /// language: beside what was made of it, or on its own.
    private func showsWait(_ wait: GenerationError, for request: DerivedTextRequest) -> Bool {
        let (source, operation) = (request.source, request.operation)
        var shown = failure(for: source, operation: operation)
        if shown == nil, case .failed(let error)? = outcome(for: source, operation: operation) { shown = error }
        guard let shown, shown.kind == .rateLimited, shown.provider == wait.provider, shown.notBefore == wait.notBefore
        else { return false }
        return failedRequest(for: source, operation: operation)?.targetLanguage == request.targetLanguage
    }

    /// Whether a request to `engine`, of `tier`, goes through `ask` before it starts, which asks a person or, when
    /// nothing can be asked, ends it unsent: one to a cloud model, unless nothing can be asked and the engine sends
    /// nothing anywhere, as a test's stand-in for one doesn't.
    private func asks(before engine: Any, tier: EngineTier) -> Bool {
        tier == .cloud && (consent != nil || engine is any SendingEngine)
    }

    /// Whether a person's request for `key` waits on what the store kept, or on their answer about sending it.
    private func isAskedFor(_ key: GenerationKey) -> Bool {
        waiting[key] != nil || asking[key] != nil || preparing[key] != nil
    }

    /// Puts away the question shown for `key`, and one being made ready for it.
    private func putAwayQuestion(_ key: GenerationKey) {
        asking[key] = nil
        preparing.removeValue(forKey: key)?.task.cancel()
    }

    // MARK: Languages

    /// What translating from one language into another needs on this Mac now: read again after the system asked to
    /// download its languages, which says nothing of whether they were.
    func status(of pair: TranslationPair) async -> TranslationPairStatus {
        await translator.status(of: pair)
    }

    /// A request to download `pair`'s languages, which the engine that translates on this Mac asks the person, after
    /// `previous`, the request still under way, if any, which it replaces.
    func languageDownload(_ pair: TranslationPair, after previous: LanguageDownload?) -> LanguageDownload {
        LanguageDownload(pair, after: previous, asking: translator)
    }

    /// Every language translations can be made in, a language in each region Translation has it in, as British and US
    /// English are downloaded apart, and what translating a text in `source` into each needs on this Mac. Nothing is
    /// said without the text's language, or of that language itself; a text in a language this Mac doesn't translate
    /// from can be translated into none.
    func translationLanguages(from source: Locale.Language?) async -> [TranslationLanguage] {
        var languages: [Locale.Language] = []
        for language in await translator.supportedLanguages() where !languages.contains(language) {
            languages.append(language)
        }
        guard let source else { return languages.map { TranslationLanguage(language: $0, status: nil) } }
        let isKnown = languages.contains { $0.isSameLanguage(as: source) }
        var result: [TranslationLanguage] = []
        for language in languages where !Task.isCancelled {
            guard !language.isSameLanguage(as: source) else {
                result.append(TranslationLanguage(language: language, status: nil))
                continue
            }
            let status = isKnown ? await translator.status(of: TranslationPair(source: source, target: language))
                : .unsupported
            result.append(TranslationLanguage(language: language, status: status))
        }
        return result
    }

    /// The language most of `text` is in, as a translation of it tells, from its start, which is enough to tell: nil
    /// where it can't tell, once the library has closed, or for a reader that stopped waiting. It is told away from the
    /// main actor, in the background, as it is told before anyone may ask for it, and the telling stops once nobody
    /// waits for it.
    func language(of text: String) async -> Locale.Language? {
        guard !isClosed, !text.isEmpty, !Task.isCancelled else { return nil }
        let supported = await translator.supportedLanguages()
        let telling = Task.detached(priority: .utility) {
            TranslationSource.mainLanguage(of: String(text.prefix(Self.languageSampleLength)), supported: supported)
        }
        return await withTaskCancellationHandler { await telling.value } onCancel: { telling.cancel() }
    }

    /// How much of a text its language is told from, in characters.
    nonisolated static let languageSampleLength = 10_000

    /// The text recognized in an image in this session, whether or not the library could keep it: nil while it is
    /// recognized, where none was found, and where none was recognized yet.
    func recognizedText(in source: ContentRef) -> String? {
        guard case .text(let text) = textInImage(source) else { return nil }
        return text
    }

    /// Whether translating the image `source` would read it first, as far as this session knows: no text was
    /// recognized in it, found to be none, or is being recognized for a person. What the store kept from before is read
    /// as a translation starts.
    func needsReading(_ source: ContentRef) -> Bool {
        if case .unknown = textInImage(source) { true } else { false }
    }

    /// Whether a request for exactly this content waits on what the store kept, which decides whether it starts, or
    /// on its text being read and looked at before a person is asked about sending it.
    func isWaitingToStart(_ source: ContentRef, operation: DerivedTextOperation) -> Bool {
        let key = Self.key(for: source, operation: operation)
        return waiting[key]?.source == source || preparing[key]?.source == source
    }

    /// Stops the job under way for an item, or the request still waiting on the store or on a person's answer. A
    /// translation of the text in an image that waits for its recognition stops that recognition too.
    func stop(_ source: ContentRef, operation: DerivedTextOperation) {
        let key = Self.key(for: source, operation: operation)
        answersNotKept[key] = nil
        answersNotKept[Self.key(for: source, operation: .extractText)] = nil
        // Without a person's recognition under way, only asked about, there is no ending for the translation that
        // waits for it to follow.
        if operation == .extractText, jobs.job(for: key).map({ $0.priority < .user }) ?? true,
           afterText[key]?.source == source {
            afterText[key] = nil
        }
        putAwayQuestion(key)
        waiting[key] = nil
        jobs.stop(key)
        let textKey = Self.key(for: source, operation: .extractText)
        if operation == .translate, afterText[textKey]?.source == source {
            afterText[textKey] = nil
            putAwayQuestion(textKey)
            jobs.stop(textKey)
        }
    }

    /// Stops every job and waits for the saves under way, as Keeptide does before it closes the library. Nothing
    /// starts or is saved after. Every caller waits until the last save has landed.
    func stopAndDrain() async {
        isClosed = true
        asking = [:]
        for preparation in preparing.values { preparation.task.cancel() }
        preparing = [:]
        jobs.stopAll()
        while let (key, save) = saves.first {
            await save.task.value
            if saves[key]?.token == save.token { saves[key] = nil }
        }
    }

    /// Whether the item shows something a job of this session made of exactly this content: text, or that it has none.
    private func hasMade(_ source: ContentRef, _ key: GenerationKey) -> Bool {
        guard let shown = outcomes[key], shown.source == source else { return false }
        return shown.isMade
    }

    /// Whether no job is under way for exactly this content, or only what Recognize Existing Images… reads of it, which
    /// the card a result column shows takes over.
    private func isFree(_ source: ContentRef, _ key: GenerationKey, forTheViewedCard: Bool) -> Bool {
        guard let job = job(for: source, operation: .extractText) else { return true }
        return forTheViewedCard && existing[key] === job
    }

    /// What the store kept of exactly this image's text shows, with no ending said, where nothing of it shows yet, as
    /// it does to a surface that reads the store again: Recognize Existing Images… keeps text without showing it.
    private func showKept(_ kept: DerivedText, of source: ContentRef, key: GenerationKey) {
        guard outcomes[key]?.source != source else { return }
        let request = DerivedTextRequest(source: source, operation: .extractText, keepsLineBreaks: kept.keepsLineBreaks)
        outcomes[key] = Shown(request: request, outcome: kept.text.isEmpty ? .noText : .saved(kept), token: UUID(),
                              engine: kept.engine)
    }

    /// One job per item, facet and operation: a clip and the snippet saved from it are separate items.
    private static func key(for source: ContentRef, operation: DerivedTextOperation) -> GenerationKey {
        GenerationKey(item: "\(source.itemID.rawValue.uuidString)/\(source.facet.rawValue)", action: operation.rawValue)
    }

    /// `token` stands for the request until another is made for its item and operation. A job's ending is taken in
    /// by `end`, by `unshown`, or by `ending`, given in its place when the job makes more than its own result.
    @discardableResult
    private func start(_ request: DerivedTextRequest, lane: JobLane, priority: JobPriority = .user,
                       options: GenerationJob.Options, generation: any GenerationSource, token: UUID = UUID(),
                       engine: String? = nil, again: (() -> Void)? = nil, unshown: Unshown? = nil,
                       ending: ((GenerationSnapshot) -> Void)? = nil) -> GenerationJob {
        let key = Self.key(for: request.source, operation: request.operation)
        // Before the job starts: starting it stops the one under way, whose end this request now outranks, and it
        // stands in for a request still waiting on the store.
        latest[key] = (token, request)
        waiting[key] = nil
        engineNames[token] = engine
        return jobs.start(key, lane: lane, priority: priority, options: options, source: generation) { [weak self] in
            defer { self?.engineNames[token] = nil }
            if let ending { return ending($0) }
            guard let unshown else {
                self?.end($0, of: request, key: key, token: token, priority: priority, again: again)
                return
            }
            unshown($0, self?.keepUnshown($0, of: request, key: key, token: token))
        }
    }

    private func end(_ snapshot: GenerationSnapshot, of request: DerivedTextRequest, key: GenerationKey,
                     token: UUID, priority: JobPriority, again: (() -> Void)?) {
        // A newer request, or the library closing, decides what the item shows.
        guard !isClosed, latest[key]?.token == token else { return }
        let engine = snapshot.info?.engine ?? engineNames[token]
        // Nobody asked for what is made in the background: one that ends with nothing to keep is said to nobody, and
        // leaves what was kept. One made for the card a column shows, which the person watches, says that the image has
        // no text, or the clip none to translate.
        let saysNothing = switch snapshot.saveDecision {
        case .discard: priority < .user
        case .clear: priority == .automatic
        case .replace, .keepIfNoCompleteResult: false
        }
        if saysNothing {
            latest[key] = nil
            // That an image has no text is kept all the same, so that it isn't read again.
            if request.operation == .extractText, snapshot.saveDecision == .clear {
                keepQuietly(snapshot, of: request, key: key, token: token, engine: engine)
            }
            if case .stopped(.yielded) = snapshot.phase { again?() }
            return
        }
        let endedBefore = lastEnded[key]
        lastEnded[key] = token
        if request.operation == .extractText, priority == .user, let waiting = afterText[key],
           waiting.source == request.source {
            afterText[key] = nil
            follow(snapshot, of: request.source, into: waiting.target, using: waiting.translator, readBy: engine)
        }
        let decision = snapshot.saveDecision
        guard decision != .discard else {
            latest[key] = nil
            // A model that declined is said to have, as a failure is; this Mac can make it instead.
            let ended: Outcome? = snapshot.phase == .finished(.refused)
                ? .failed(Self.declined(request.operation, by: engine)) : Self.outcome(of: snapshot, saved: nil)
            let outcome = ended.map(stamped)
            // The provider that asked to wait isn't sent the request again before then, whatever ends meanwhile.
            if case .failed(let error)? = outcome { keepWait(error, of: request, key: key) }
            switch outcome {
            case nil:
                // A job stopped, or cut off, leaves what the item showed before it.
                break
            case .failed(let error)? where hasMade(request.source, key):
                // So does a failure, once something was made of this content in this session, and it says why.
                outcomes[key]?.failure = (error, token, request)
            case let outcome?:
                show(outcome, for: key, request: request, token: token, engine: engine)
            }
            return
        }
        // Until the save lands, the item shows what the job made, or that it found nothing, which the store is told
        // too: the text kept before goes.
        restores[token] = outcomes[key]
        show(decision == .clear ? .noText : .saving(snapshot.text(), request, status: Self.status(of: snapshot)),
             for: key, request: request, token: token, engine: engine)
        let store = store
        let identity = identity
        let earlier = saves[key]?.task
        let save = Task { [weak self] in
            await earlier?.value
            let outcome: Outcome?
            do {
                if decision == .clear {
                    // Nothing found replaces what was kept, while the store takes it: a recognition keeps that the
                    // image has no text, and a translation keeps none. An item that went meanwhile, perhaps to come
                    // back, keeps what it had, and the job came to nothing it could keep.
                    let taken = request.operation == .extractText
                        ? try await store.save(snapshot, for: request, expecting: identity) != nil
                        : try await store.clear(request.source, operation: request.operation, expecting: identity)
                    outcome = taken ? .noText : .failed(.contentUnavailable)
                } else {
                    let saved = try await store.save(snapshot, for: request, expecting: identity)
                    outcome = Self.outcome(of: snapshot, saved: saved)
                }
            } catch {
                // The image has no text, whether or not the store could let go of what it kept before.
                outcome = decision == .clear ? .noText
                    : .notSaved(snapshot.text(), request, status: Self.status(of: snapshot))
            }
            self?.saved(outcome, for: key, request: request, token: token, priority: priority, endedBefore: endedBefore,
                        engine: engine)
        }
        saves[key] = (token, save)
    }

    /// An outcome as it is kept: a request the provider turned away for too many requests says when trying again may
    /// help, counted from now, as the provider said only how long to wait.
    private func stamped(_ outcome: Outcome) -> Outcome {
        guard case .failed(var error) = outcome, error.kind == .rateLimited, let wait = error.retryAfter,
              error.notBefore == nil else { return outcome }
        let (seconds, attoseconds) = wait.components
        error.notBefore = now().addingTimeInterval(TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18)
        return .failed(error)
    }

    /// Keeps the wait a failure asks for, where a provider turned the request away for too many requests and said how
    /// long to wait, in place of any it asked for before for the same content and language. Waits whose time has come
    /// go.
    private func keepWait(_ error: GenerationError, of request: DerivedTextRequest, key: GenerationKey) {
        guard error.kind == .rateLimited, error.notBefore != nil, let provider = error.provider else { return }
        let now = now()
        waits = waits.compactMapValues { kept in
            let live = kept.filter { Self.holds($0.error, at: now) }
            return live.isEmpty ? nil : live
        }
        let target = request.targetLanguage
        waits[key, default: []].removeAll {
            $0.source == request.source && $0.error.provider == provider && $0.target == target
        }
        waits[key, default: []].append(Wait(source: request.source, target: target, error: error))
    }

    /// Keeps what a job nobody watched found, without saying it: that an image has no text. It is saved in turn with
    /// the item's other saves, and closing the library waits for it.
    private func keepQuietly(_ snapshot: GenerationSnapshot, of request: DerivedTextRequest, key: GenerationKey,
                             token: UUID, engine: String?) {
        let store = store
        let identity = identity
        let earlier = saves[key]?.task
        let save = Task { [weak self] in
            await earlier?.value
            let isKept = (try? await store.save(snapshot, for: request, expecting: identity)) != nil
            guard let self else { return }
            if saves[key]?.token == token { saves[key] = nil }
            // Kept, it is what the item shows, as it is to a surface that reads the store again: its column says so,
            // and asking for the text shows it rather than starting nothing. No ending is said, and anything shown of
            // this content meanwhile stays.
            if isKept, outcomes[key]?.source != request.source {
                outcomes[key] = Shown(request: request, outcome: .noText, token: token, engine: engine)
            }
        }
        saves[key] = (token, save)
    }

    /// Keeps what a job made without the item showing it, as for Recognize Existing Images…: its text, or that the
    /// image has none, goes to the store in turn with the item's other saves, and closing the library waits for it.
    /// Nothing is shown or said, so that a run through the library holds none of its text here and changes nothing a
    /// surface watches; a surface that reads the store again shows it. Returns the save, which says whether the store
    /// took it: nil with nothing to keep, once a newer request took the item over, or as the library closes.
    private func keepUnshown(_ snapshot: GenerationSnapshot, of request: DerivedTextRequest, key: GenerationKey,
                             token: UUID) -> Task<Bool, Never>? {
        guard !isClosed, latest[key]?.token == token else { return nil }
        latest[key] = nil
        guard snapshot.saveDecision != .discard else { return nil }
        let store = store
        let identity = identity
        let earlier = saves[key]?.task
        let save = Task { [weak self] in
            await earlier?.value
            let isKept = (try? await store.save(snapshot, for: request, expecting: identity)) != nil
            if self?.saves[key]?.token == token { self?.saves[key] = nil }
            return isKept
        }
        saves[key] = (token, Task { _ = await save.value })
        return save
    }

    /// A save landed. What it came to shows while the item still shows what the job made: no later job has ended with
    /// something of its own to show meanwhile, though one may have been stopped, or have failed and said why. What the
    /// store didn't take leaves what the item showed before the job: text from a job stopped or cut off, as it was; a
    /// whole text, or finding none, as a failure does, saying why, once something was made of the content.
    private func saved(_ outcome: Outcome?, for key: GenerationKey, request: DerivedTextRequest, token: UUID,
                       priority: JobPriority, endedBefore: UUID?, engine: String?) {
        let source = request.source
        if saves[key]?.token == token { saves[key] = nil }
        if latest[key]?.token == token { latest[key] = nil }
        let before = restores.removeValue(forKey: token)
        // What was made in the background that nobody asked for or watched says nothing of a save the store didn't
        // take: the item shows what it showed before, ending included.
        let unwatched = priority == .automatic && !viewed.contains(key)
        let cameTo: Shown?
        switch outcome {
        case .failed? where unwatched, .notSaved? where unwatched:
            cameTo = before
            if lastEnded[key] == token { lastEnded[key] = endedBefore }
        case .failed(let error)? where before.map({ $0.source == source && $0.isMade }) == true:
            cameTo = before.map { kept in
                var kept = kept
                kept.failure = (error, token, request)
                return kept
            }
        case let outcome?:
            cameTo = Shown(request: request, outcome: outcome, token: token, engine: engine)
        case nil:
            cameTo = before
        }
        // A later save that would bring this text back if its own isn't kept brings back what this save came to.
        for (later, shown) in restores where shown.token == token { restores[later] = Self.cameTo(cameTo, for: shown) }
        guard let shown = outcomes[key], shown.token == token else { return }
        outcomes[key] = Self.cameTo(cameTo, for: shown)
    }

    /// What a save came to, in place of the text it saved as `shown` showed it. A later failure that left that text
    /// stays with what the save came to, while that is something made; otherwise the failure is what the item shows, as
    /// the latest job's ending.
    private static func cameTo(_ cameTo: Shown?, for shown: Shown) -> Shown? {
        guard let failure = shown.failure else { return cameTo }
        guard var cameTo, cameTo.isMade else {
            return Shown(request: failure.request, outcome: .failed(failure.error), token: failure.token)
        }
        cameTo.failure = failure
        return cameTo
    }

    private func show(_ outcome: Outcome, for key: GenerationKey, request: DerivedTextRequest, token: UUID,
                      engine: String? = nil) {
        outcomes[key] = Shown(request: request, outcome: outcome, token: token, engine: engine)
    }

    /// Why nothing was made of a request the model declined, named for the model where it said its name. Only a cloud
    /// model declines.
    private static func declined(_ operation: DerivedTextOperation, by engine: String?) -> GenerationError {
        let what = operation == .translate ? "translate this text" : "read the text in this image"
        return GenerationError(kind: .declined, message: "\(engine ?? "The cloud model") declined to \(what).")
    }

    /// What `engine`, of `tier`, is called where it is named: a cloud model by its own name, this Mac's as this Mac.
    private static func name(of engine: Any, tier: EngineTier) -> String? {
        if let sending = engine as? any SendingEngine { return sending.model.displayName }
        return tier == .cloud ? nil : GenerationInfo.onThisMac
    }

    /// How whole a snapshot's text is, as the store keeps it.
    private static func status(of snapshot: GenerationSnapshot) -> DerivedTextStatus {
        switch snapshot.phase {
        case .finished(.completed): .complete
        case .finished(.truncated): .truncated
        default: .stopped
        }
    }

    private static func outcome(of snapshot: GenerationSnapshot, saved: DerivedText?) -> Outcome? {
        if let saved { return .saved(saved) }
        switch snapshot.phase {
        // A whole result the store didn't take: its item changed or went, or the library is another one now.
        case .finished(.completed): return snapshot.hasText ? .failed(.contentUnavailable) : .noText
        case .failed(let error): return .failed(error)
        default: return nil
        }
    }
}

/// A generation that goes only while `check`, read on the main actor as it starts, finds nothing against it.
private struct CheckedSource: GenerationSource {
    let check: @MainActor @Sendable () -> GenerationError?
    let source: any GenerationSource

    func events() -> AsyncThrowingStream<GenerationEvent, any Error> {
        let check = check
        let source = source
        return AsyncThrowingStream { continuation in
            let task = Task {
                if let error = await check() {
                    continuation.finish(throwing: error)
                    return
                }
                guard !Task.isCancelled else { return continuation.finish() }
                do {
                    for try await event in source.events() { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// A source that ends at once with `error`, having asked nothing of anyone.
struct FailingSource: GenerationSource {
    let error: GenerationError

    func events() -> AsyncThrowingStream<GenerationEvent, any Error> {
        let error = error
        return AsyncThrowingStream { $0.finish(throwing: error) }
    }
}
