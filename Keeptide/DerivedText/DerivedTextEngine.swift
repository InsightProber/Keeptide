import CoreGraphics
import Foundation
import Translation

/// Where an engine does its work, in the three tiers a person chooses between. The tier decides the lane its jobs run
/// in: work on this Mac goes one job at a time, and requests to cloud models up to three at once (`JobCenter`).
enum EngineTier: Equatable, Sendable {
    /// Apple's frameworks on this Mac: Vision, Translation and Natural Language.
    case onThisMac
    /// Apple Intelligence on this Mac, on a Mac that has it. No engine uses it yet.
    case appleIntelligence
    /// A cloud model a person set up with their own API key (`CloudEngine`).
    case cloud

    var lane: JobLane {
        switch self {
        case .onThisMac, .appleIntelligence: .onDevice
        case .cloud: .cloud
        }
    }
}

/// Recognizes the text in an image.
protocol TextRecognitionEngine: Sendable {
    var tier: EngineTier { get }

    /// A source that reads the image with `image` once its stream is read and recognizes the text in it, laid out line
    /// by line or as paragraphs (`TextInImage.text(keepingLineBreaks:)`).
    func recognizeText(in image: @escaping @Sendable () async throws -> CGImage,
                       keepingLineBreaks: Bool) -> any GenerationSource
}

/// Translates text.
protocol TranslationEngine: Sendable {
    var tier: EngineTier { get }

    /// The languages it translates from and into.
    func supportedLanguages() async -> [Locale.Language]
    /// What translating from one language into another needs on this Mac.
    func status(of pair: TranslationPair) async -> TranslationPairStatus
    /// A source that reads the text with `text` once its stream is read and translates it into `target`: from
    /// `source` when a person chose it, or else from the languages detected in it.
    func translate(_ text: @escaping @Sendable () async throws -> String, from source: Locale.Language?,
                   to target: Locale.Language) -> any GenerationSource
    /// Asks the person to download the languages `session` translates between, where this engine needs them on this
    /// Mac: the system asks in its own sheet over the window of the view whose translation task gave the session. It
    /// returns once they answer, whether or not they downloaded.
    func askToDownloadLanguages(in session: TranslationSession) async
}

extension TranslationEngine {
    /// An engine that doesn't translate on this Mac needs nothing downloaded, and asks nothing. One that does asks, or
    /// Download… does nothing.
    func askToDownloadLanguages(in session: TranslationSession) async {}
}

/// Translates text, and can read the text in an image and translate it in one request, as a cloud model that reads
/// images does.
protocol ImageTranslationEngine: TranslationEngine {
    /// Whether it reads images; one that doesn't, or isn't known to, is given text that was read first.
    var readsImages: Bool { get }
    /// A source that reads the image with `image` once its stream is read, and answers with the text in it, laid out
    /// line by line or as paragraphs, between `PromptTask.imageTextTag` tags, then its translation into `target`
    /// between `PromptTask.translationTag` tags.
    func translateImage(_ image: @escaping @Sendable () async throws -> CGImage, to target: Locale.Language,
                        keepingLineBreaks: Bool) -> any GenerationSource
}

/// An engine that sends what it is given to a cloud model, which a person may be asked about first.
protocol SendingEngine: Sendable {
    /// The model it sends to, and so the provider.
    var model: CatalogModel { get }
    /// What sending `text` to be translated into `target` is likely to cost, as this Mac roughly counts the request.
    /// An image isn't estimated before it is read.
    func estimate(translating text: String, from source: Locale.Language?, into target: Locale.Language)
        -> CostEstimate?
}

/// An engine a person may choose for a request of theirs: one that reads the text in images and translates, as a cloud
/// model does.
typealias ChosenEngine = TextRecognitionEngine & ImageTranslationEngine

/// The engine a person chose for a request that can't go to it, and why: as when Settings › AI chose a cloud model
/// whose provider has no key. A request for it ends with `reason` as it would start, before anything is read, asked or
/// sent; one that wouldn't start, as a result made already shows instead, says nothing of it.
struct RefusedEngine: ChosenEngine {
    let reason: GenerationError

    /// It stands for the cloud model a person chose.
    var tier: EngineTier { .cloud }
    var readsImages: Bool { false }

    func recognizeText(in image: @escaping @Sendable () async throws -> CGImage,
                       keepingLineBreaks: Bool) -> any GenerationSource {
        FailingSource(error: reason)
    }

    func supportedLanguages() async -> [Locale.Language] { [] }

    func status(of pair: TranslationPair) async -> TranslationPairStatus { .unsupported }

    func translate(_ text: @escaping @Sendable () async throws -> String, from source: Locale.Language?,
                   to target: Locale.Language) -> any GenerationSource {
        FailingSource(error: reason)
    }

    func translateImage(_ image: @escaping @Sendable () async throws -> CGImage, to target: Locale.Language,
                        keepingLineBreaks: Bool) -> any GenerationSource {
        FailingSource(error: reason)
    }
}

/// A language translations can be made in, and what translating a text into it needs on this Mac.
struct TranslationLanguage: Equatable, Sendable {
    /// The language as Translation lists it, in one of the regions it has the language in.
    let language: Locale.Language
    /// Nil where that isn't known: without the text's language, or for that language itself.
    let status: TranslationPairStatus?
}
