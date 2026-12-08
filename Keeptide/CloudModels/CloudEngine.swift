import CoreGraphics
import Foundation

/// The prompts a person keeps for each task, as they are when a request is made with them.
struct CloudPrompts: Equatable, Sendable {
    var textRecognition: String
    var translation: String
}

/// How a cloud model is asked for each task: the person's prompt for it, filled in with their languages and laid out as
/// Settings says, in a request shaped as the catalog says the model takes one. `CloudEngine` sends the requests made
/// here, and Settings › AI's example request shows them for made-up content, sending nothing; neither can say other
/// than the other.
struct CloudRequests: Sendable {
    /// What the instructions say after the guardrail when the text in an image is wanted as paragraphs: the person's
    /// prompt may ask to keep line breaks, and this asks otherwise.
    static let joiningLines = "Whatever the instructions above say about line breaks, join the lines of each "
        + "paragraph of the text in the image into one line, and keep a blank line between paragraphs."

    let model: CatalogModel
    let prompts: CloudPrompts
    /// The person's languages, which the text in an image is most likely in.
    let preferredLanguages: [Locale.Language]

    /// Reading the text in `image`, laid out line by line or as paragraphs.
    func textRecognition(of image: ModelRequest.Input, keepingLineBreaks: Bool) -> ModelRequest {
        request(Self.textRecognitionInstructions(from: prompts.textRecognition, preferred: preferredLanguages,
                                                 keepingLineBreaks: keepingLineBreaks), input: image)
    }

    /// Translating `text` from `source`, where it is known, into `target`.
    func translation(of text: String, from source: Locale.Language?, to target: Locale.Language) -> ModelRequest {
        request(Self.translationInstructions(from: prompts.translation, source: source, target: target,
                                             preferred: preferredLanguages), input: .text(text))
    }

    /// Reading the text in `image` and translating it into `target` in one request: the text, laid out line by line or
    /// as paragraphs, then its translation, each in a tag of its own (`PromptTask.imageTranslationInstructions`).
    func imageTranslation(of image: ModelRequest.Input, to target: Locale.Language,
                          keepingLineBreaks: Bool) -> ModelRequest {
        request(Self.imageTranslationInstructions(from: prompts, target: target, preferred: preferredLanguages,
                                                  keepingLineBreaks: keepingLineBreaks), input: image)
    }

    /// The instructions for reading the text in an image with `prompt`. The prompt names no language to translate into;
    /// the person's first stands in.
    static func textRecognitionInstructions(from prompt: String, preferred: [Locale.Language],
                                            keepingLineBreaks: Bool) -> String {
        let languages = PromptLanguages(source: nil, target: preferred.first ?? Locale.Language(identifier: "en"),
                                        preferred: preferred)
        return laidOut(PromptTask.textRecognition.instructions(from: prompt, languages: languages),
                       keepingLineBreaks: keepingLineBreaks)
    }

    /// The instructions for translating from `source`, where it is known, into `target` with `prompt`.
    static func translationInstructions(from prompt: String, source: Locale.Language?, target: Locale.Language,
                                        preferred: [Locale.Language]) -> String {
        let languages = PromptLanguages(source: source, target: target, preferred: preferred)
        return PromptTask.translation.instructions(from: prompt, languages: languages)
    }

    /// The instructions for reading the text in an image and translating it into `target` in one request, with both of
    /// `prompts`.
    static func imageTranslationInstructions(from prompts: CloudPrompts, target: Locale.Language,
                                             preferred: [Locale.Language], keepingLineBreaks: Bool) -> String {
        let languages = PromptLanguages(source: nil, target: target, preferred: preferred)
        return laidOut(PromptTask.imageTranslationInstructions(recognition: prompts.textRecognition,
                                                               translation: prompts.translation, languages: languages),
                       keepingLineBreaks: keepingLineBreaks)
    }

    private static func laidOut(_ instructions: String, keepingLineBreaks: Bool) -> String {
        keepingLineBreaks ? instructions : instructions + "\n\n" + joiningLines
    }

    /// The request the model is sent with `instructions` and `input`, shaped as the catalog says it takes one.
    private func request(_ instructions: String, input: ModelRequest.Input) -> ModelRequest {
        ModelRequest(model: model.id, modelName: model.displayName, instructions: instructions, input: input,
                     maxOutputTokens: model.outputLimit, thinking: model.thinking, effort: model.effort)
    }
}

/// A cloud model a person set up, as the engine for the text in an image and for translation. Each request goes to the
/// model with the person's key and the prompt they keep for its task, shaped as the catalog says the model takes it;
/// an image goes drawn again on this Mac (`SentImage`). Nothing is read until the generation is read: then the key,
/// which must be the model's provider's, and only then the clip. Nothing is sent when either can't be had.
struct CloudEngine: TextRecognitionEngine, ImageTranslationEngine, SendingEngine {
    let model: CatalogModel
    let prompts: CloudPrompts
    /// The person's languages, which the text in an image is most likely in.
    let preferredLanguages: [Locale.Language]
    /// Reads the key of the model's provider, as a request is about to be sent.
    let key: @Sendable () async throws -> APIKey
    let client: ModelClient
    /// The languages a translation can be made into, as the language menu lists them.
    let languages: @Sendable () async -> [Locale.Language]
    /// Counts each request the model began to answer in the month's usage, once, before its stream finishes: with what
    /// it cost by the catalog's price, or nil where that isn't known, for a model without a price, or an answer that
    /// didn't come to its end or didn't say how much it used. A request turned away isn't counted: before an answer, or
    /// with a refusal before any text or what it used. It is called from the request's own task, not on the main
    /// actor.
    let countRequest: @Sendable (_ cost: Double?) -> Void

    var tier: EngineTier { .cloud }

    /// Whether the model is known to read images, as its provider or the catalog says.
    var readsImages: Bool { model.readsImages == true }

    /// How the model is asked for each task, as each request here is made.
    var requests: CloudRequests {
        CloudRequests(model: model, prompts: prompts, preferredLanguages: preferredLanguages)
    }

    func recognizeText(in image: @escaping @Sendable () async throws -> CGImage,
                       keepingLineBreaks: Bool) -> any GenerationSource {
        request(readsImage: true) { [requests] in
            requests.textRecognition(of: try await Self.sent(image), keepingLineBreaks: keepingLineBreaks)
        }
    }

    func supportedLanguages() async -> [Locale.Language] {
        await languages()
    }

    /// A cloud model needs nothing on this Mac for any pair.
    func status(of pair: TranslationPair) async -> TranslationPairStatus {
        .installed
    }

    func translate(_ text: @escaping @Sendable () async throws -> String, from source: Locale.Language?,
                   to target: Locale.Language) -> any GenerationSource {
        request(readsImage: false) { [requests] in
            requests.translation(of: try await text(), from: source, to: target)
        }
    }

    /// What translating `text` into `target` is likely to cost, as this Mac roughly counts the request it would send:
    /// the person's prompt for translation, filled in, and the text.
    func estimate(translating text: String, from source: Locale.Language?, into target: Locale.Language)
        -> CostEstimate? {
        let request = requests.translation(of: text, from: source, to: target)
        return CostEstimate(for: request, task: .translate, inputTokens: TokenEstimate.rough(request) ?? 0,
                            counted: false, price: model.price)
    }

    /// A source that reads the text in the image `image` gives and translates it into `target` in one request
    /// (`CloudRequests.imageTranslation(of:to:keepingLineBreaks:)`).
    func translateImage(_ image: @escaping @Sendable () async throws -> CGImage, to target: Locale.Language,
                        keepingLineBreaks: Bool) -> any GenerationSource {
        request(readsImage: true) { [requests] in
            requests.imageTranslation(of: try await Self.sent(image), to: target, keepingLineBreaks: keepingLineBreaks)
        }
    }

    /// What a result column says when the clip can't be read or sent as it is: the item is gone, changed or damaged,
    /// or its image can't be read, is too large, or would be too small to read once scaled. A stop stays a stop.
    static func failure(for error: any Error) -> any Error {
        switch error {
        case is GenerationError, is CancellationError:
            error
        case StoreError.notFound, StoreError.staleReference, PasteRefusal.contentUnavailable,
             PasteboardWriterError.nonActionableContent, PasteboardWriterError.invalidRepresentationBytes:
            GenerationError.contentUnavailable
        case PreviewLoadError.couldNotDecodeImage, PreviewLoadError.invalidImageDimensions,
             SentImage.Failure.notEncoded:
            GenerationError(kind: .contentUnavailable, message: "This image couldn't be read.")
        case PreviewLoadError.originalImageTooLarge:
            GenerationError(kind: .imageTooLarge, message: "This image is too large to send.")
        case SentImage.Failure.wouldBeUnreadable:
            GenerationError(kind: .imageTooLongForCloud,
                            message: "This image is too long for a cloud model to read its text. Use this Mac instead.")
        default:
            GenerationError(kind: .contentUnavailable, message: "This item couldn't be read.")
        }
    }

    /// A source that, once read, reads the key and then the request `make` makes, which reads the clip, and streams the
    /// model's answer to it. A key that can't be had, or isn't the provider's, ends it with
    /// `GenerationError.Kind.keyUnavailable`; an image for a model that reads none ends it before anything is read.
    private func request(readsImage: Bool,
                         make: @escaping @Sendable () async throws -> ModelRequest) -> any GenerationSource {
        PreparedSource(answered: { [model, countRequest] usage in
            guard let price = model.price, let inputTokens = usage?.inputTokens,
                  let outputTokens = usage?.outputTokens else {
                countRequest(nil)
                return
            }
            countRequest(price.cost(input: inputTokens, output: outputTokens))
        }) { [self] in
            if readsImage, model.readsImages == false {
                throw GenerationError(kind: .modelUnavailable,
                                      message: "\(model.displayName) doesn't read images. Choose another model.")
            }
            let apiKey: APIKey
            do {
                apiKey = try await key()
                // Only the provider's own key goes to it.
                try apiKey.check(for: model.provider)
            } catch let error as CredentialError {
                throw GenerationError(kind: .keyUnavailable, message: error.reasonForRequest(to: model.provider))
            }
            // A key can take a while, as when the keychain asks the person; stopped meanwhile, nothing more is done.
            try Task.checkCancellation()
            let request: ModelRequest
            do {
                request = try await make()
            } catch {
                throw Self.failure(for: error)
            }
            return switch model.provider {
            case .anthropic: AnthropicMessagesSource(client: client, key: apiKey, request: request)
            case .openAI: OpenAIResponsesSource(client: client, key: apiKey, request: request)
            }
        }
    }

    /// The image `image` gives, as it is sent.
    private static func sent(_ image: @Sendable () async throws -> CGImage) async throws -> ModelRequest.Input {
        let sent = try SentImage(try await image())
        return .image(sent.data, mediaType: sent.mediaType)
    }
}

extension CredentialError {
    /// Why a request couldn't have `provider`'s key, as a result column says it: as the keychain says it, or, for a
    /// key that isn't one of the provider's, what to do about it, rather than the words written for adding a key.
    func reasonForRequest(to provider: ProviderPreset.ID) -> String {
        switch self {
        case .missing, .unreadable:
            message
        default:
            "The key kept for \(provider.displayName) isn't one of its API keys. Replace it in Settings › AI."
        }
    }
}

/// A generation that first makes its request, then streams the answer. Stopped while it makes the request, it sends
/// nothing; stopped later, its request is stopped. Once an answer that began ends, however it ends, and before its
/// stream finishes, `answered` hears what the provider last said it used, or nil when the answer didn't come to its end.
/// A refusal before any text or what was used isn't an answer: a provider says so of a request it turns away by its
/// policies before answering it, as OpenAI does.
private struct PreparedSource: GenerationSource {
    let answered: @Sendable (GenerationUsage?) -> Void
    let prepare: @Sendable () async throws -> any GenerationSource

    func events() -> AsyncThrowingStream<GenerationEvent, any Error> {
        let prepare = prepare
        let answered = answered
        return AsyncThrowingStream { continuation in
            let task = Task {
                var began = false
                var saidAnything = false
                var turnedAway = false
                var ended = false
                var usage: GenerationUsage?
                func count() {
                    if began, !turnedAway { answered(ended ? usage : nil) }
                }
                do {
                    let source = try await prepare()
                    try Task.checkCancellation()
                    for try await event in source.events() {
                        switch event {
                        case .started: began = true
                        case .finished(let reason):
                            ended = true
                            turnedAway = reason == .refused && !saidAnything
                        case .usage(let used):
                            usage = used
                            saidAnything = true
                        default: saidAnything = true
                        }
                        continuation.yield(event)
                    }
                    count()
                    continuation.finish()
                } catch {
                    count()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
