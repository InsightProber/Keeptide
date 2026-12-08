import CoreGraphics
import Foundation
import Translation
import XCTest
@testable import Keeptide

/// A clock that moves only when a test moves it.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct Sleeper {
        let id: UUID
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [Sleeper] = []

    var now: Instant { lock.withLock { current } }

    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = lock.withLock {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline <= current { return .success(()) }
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let sleeper = lock.withLock { () -> Sleeper? in
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [Sleeper] in
            current = current.advanced(by: duration)
            let due = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return due
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// A source a test drives by hand. It sends events, ends or fails the stream, and records whether the job
/// cancelled it.
final class ControlledSource: GenerationSource, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<GenerationEvent, any Error>.Continuation?
    private var starts = 0
    private var cancelled = false

    var startCount: Int { lock.withLock { starts } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func events() -> AsyncThrowingStream<GenerationEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: GenerationEvent.self, throwing: (any Error).self)
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination { self?.markCancelled() }
        }
        lock.withLock {
            self.continuation = continuation
            starts += 1
        }
        return stream
    }

    func send(_ events: GenerationEvent..., file: StaticString = #filePath, line: UInt = #line) {
        guard let continuation = lock.withLock({ continuation }) else {
            return XCTFail("The source hasn't started", file: file, line: line)
        }
        for event in events { continuation.yield(event) }
    }

    func end(throwing error: (any Error)? = nil) {
        lock.withLock { continuation }?.finish(throwing: error)
    }

    private func markCancelled() {
        lock.withLock { cancelled = true }
    }
}

/// Waits, a few milliseconds at a time, until `condition` holds.
@MainActor
func waitUntil(
    _ description: String, timeout: Duration = .seconds(5), file: StaticString = #filePath, line: UInt = #line,
    _ condition: () -> Bool
) async {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        if ContinuousClock.now >= deadline {
            return XCTFail("Timed out waiting until \(description)", file: file, line: line)
        }
        try? await Task.sleep(for: .milliseconds(2))
    }
}

/// A recognizer whose sources a test drives by hand. It records what it was asked for.
final class ScriptedRecognizer: TextRecognitionEngine, @unchecked Sendable {
    let tier: EngineTier
    private let lock = NSLock()
    private var requests: [(source: ControlledSource, image: @Sendable () async throws -> CGImage, keeps: Bool)] = []

    init(tier: EngineTier = .onThisMac) {
        self.tier = tier
    }

    func recognizeText(in image: @escaping @Sendable () async throws -> CGImage,
                       keepingLineBreaks: Bool) -> any GenerationSource {
        let source = ControlledSource()
        lock.withLock { requests.append((source, image, keepingLineBreaks)) }
        return source
    }

    var layouts: [Bool] { lock.withLock { requests.map(\.keeps) } }

    func source(_ index: Int) -> ControlledSource? {
        lock.withLock { index < requests.count ? requests[index].source : nil }
    }

    func image(_ index: Int) -> @Sendable () async throws -> CGImage {
        lock.withLock { requests[index].image }
    }
}

/// A translation engine whose sources a test drives by hand. It records what it was asked for.
final class ScriptedTranslator: TranslationEngine, @unchecked Sendable {
    struct Request {
        let text: @Sendable () async throws -> String
        let source: Locale.Language?
        let target: Locale.Language
        let generation: ControlledSource
    }

    let tier: EngineTier
    private let lock = NSLock()
    private var requests: [Request] = []
    private var scriptedLanguages: [Locale.Language] = []
    private var scriptedStatuses: [TranslationPair: TranslationPairStatus] = [:]
    private var holdsStatuses = false
    private var heldStatuses: [CheckedContinuation<Void, Never>] = []

    init(tier: EngineTier = .onThisMac) {
        self.tier = tier
    }

    /// The languages it says it translates, and what each pair needs on this Mac; a pair not given needs nothing.
    func script(languages: [String], statuses: [(from: String, to: String, TranslationPairStatus)] = []) {
        lock.withLock {
            scriptedLanguages = languages.map(Locale.Language.init(identifier:))
            scriptedStatuses = Dictionary(statuses.map { from, to, status in
                (TranslationPair(source: Locale.Language(identifier: from), target: Locale.Language(identifier: to)),
                 status)
            }, uniquingKeysWith: { _, last in last })
        }
    }

    func supportedLanguages() async -> [Locale.Language] { lock.withLock { scriptedLanguages } }

    func status(of pair: TranslationPair) async -> TranslationPairStatus {
        await withCheckedContinuation { continuation in
            let held = lock.withLock {
                guard holdsStatuses else { return false }
                heldStatuses.append(continuation)
                return true
            }
            if !held { continuation.resume() }
        }
        return lock.withLock { scriptedStatuses[pair] ?? .installed }
    }

    /// From now on, what a pair needs is answered only once `releaseStatuses()` is called.
    func holdStatuses() {
        lock.withLock { holdsStatuses = true }
    }

    /// How many askers wait for what a pair needs.
    var waitingForStatus: Int { lock.withLock { heldStatuses.count } }

    func releaseStatuses() {
        let held = lock.withLock {
            holdsStatuses = false
            defer { heldStatuses = [] }
            return heldStatuses
        }
        held.forEach { $0.resume() }
    }

    func translate(_ text: @escaping @Sendable () async throws -> String, from source: Locale.Language?,
                   to target: Locale.Language) -> any GenerationSource {
        let generation = ControlledSource()
        lock.withLock { requests.append(Request(text: text, source: source, target: target, generation: generation)) }
        return generation
    }

    func request(_ index: Int) -> Request? {
        lock.withLock { index < requests.count ? requests[index] : nil }
    }

    /// The pairs it was asked to download languages for, from a view's translation task, in order. A stand-in: it
    /// never reaches the system's sheet. What the person does when asked is scripted with `script`, as `asked` does.
    var downloadsAsked: [TranslationPair] { lock.withLock { askedDownloads } }
    private var askedDownloads: [TranslationPair] = []
    /// Called as the person answers, before the ask returns: what they do, such as downloading the languages.
    var asked: (@Sendable () -> Void)? {
        get { lock.withLock { onAsked } }
        set { lock.withLock { onAsked = newValue } }
    }
    private var onAsked: (@Sendable () -> Void)?
    private var holdsAsks = false
    private var heldAsks: [CheckedContinuation<Void, Never>] = []

    /// From now on, an ask waits for its answer until `releaseAsks()` is called, as the system's sheet waits.
    func holdAsks() {
        lock.withLock { holdsAsks = true }
    }

    /// How many asks wait for their answer.
    var waitingToAsk: Int { lock.withLock { heldAsks.count } }

    func releaseAsks() {
        let held = lock.withLock {
            holdsAsks = false
            defer { heldAsks = [] }
            return heldAsks
        }
        held.forEach { $0.resume() }
    }

    func askToDownloadLanguages(in session: TranslationSession) async {
        guard let source = session.sourceLanguage, let target = session.targetLanguage else { return }
        lock.withLock { askedDownloads.append(TranslationPair(source: source, target: target)) }
        await withCheckedContinuation { continuation in
            let held = lock.withLock {
                guard holdsAsks else { return false }
                heldAsks.append(continuation)
                return true
            }
            if !held { continuation.resume() }
        }
        lock.withLock { onAsked }?()
    }
}

/// A stand-in for a cloud model that recognizes the text in images, translates text, and reads the text in an image
/// and translates it in one request, whose sources a test drives by hand. It recognizes as `recognizer` does,
/// translates text as `text` does, and records the images it was asked to read and translate. It doesn't say it sends
/// anything anywhere, so a coordinator that asks nothing gives it requests as they come; `SendingImageTranslator`
/// does.
class ScriptedImageTranslator: TextRecognitionEngine, ImageTranslationEngine, @unchecked Sendable {
    struct ImageRequest {
        let image: @Sendable () async throws -> CGImage
        let target: Locale.Language
        let keepsLineBreaks: Bool
        let generation: ControlledSource
    }

    let tier = EngineTier.cloud
    let readsImages: Bool
    let model: CatalogModel
    /// What it recognizes in images.
    let recognizer = ScriptedRecognizer(tier: .cloud)
    /// What it translates of text.
    let text = ScriptedTranslator(tier: .cloud)
    private let lock = NSLock()
    private var images: [ImageRequest] = []
    private var estimated: CostEstimate?

    init(readsImages: Bool = true, model: CatalogModel = CatalogModel(
        provider: .anthropic, id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", outputLimit: 8_192)) {
        self.readsImages = readsImages
        self.model = model
    }

    /// From now on, what it says any translation is likely to cost.
    func estimate(_ estimate: CostEstimate?) {
        lock.withLock { estimated = estimate }
    }

    func estimate(translating text: String, from source: Locale.Language?, into target: Locale.Language)
        -> CostEstimate? {
        lock.withLock { estimated }
    }

    func recognizeText(in image: @escaping @Sendable () async throws -> CGImage,
                       keepingLineBreaks: Bool) -> any GenerationSource {
        recognizer.recognizeText(in: image, keepingLineBreaks: keepingLineBreaks)
    }

    func supportedLanguages() async -> [Locale.Language] { await text.supportedLanguages() }

    func status(of pair: TranslationPair) async -> TranslationPairStatus { await text.status(of: pair) }

    func translate(_ text: @escaping @Sendable () async throws -> String, from source: Locale.Language?,
                   to target: Locale.Language) -> any GenerationSource {
        self.text.translate(text, from: source, to: target)
    }

    func translateImage(_ image: @escaping @Sendable () async throws -> CGImage, to target: Locale.Language,
                        keepingLineBreaks: Bool) -> any GenerationSource {
        let generation = ControlledSource()
        lock.withLock {
            images.append(ImageRequest(image: image, target: target, keepsLineBreaks: keepingLineBreaks,
                                       generation: generation))
        }
        return generation
    }

    func imageRequest(_ index: Int) -> ImageRequest? {
        lock.withLock { index < images.count ? images[index] : nil }
    }
}

/// A stand-in for a cloud model that says it sends what it is given to its `model`, as `CloudEngine` does: a person is
/// asked before anything is given to it, and a coordinator that can't ask gives it nothing.
final class SendingImageTranslator: ScriptedImageTranslator, SendingEngine, @unchecked Sendable {}

/// The `index`th image the translator was asked to read, once its job has started reading it.
@MainActor
func startedImageTranslation(_ translator: ScriptedImageTranslator, _ index: Int, file: StaticString = #filePath,
                             line: UInt = #line) async throws -> ControlledSource {
    await waitUntil("image \(index) is read", file: file, line: line) {
        (translator.imageRequest(index)?.generation.startCount ?? 0) > 0
    }
    return try XCTUnwrap(translator.imageRequest(index)?.generation, file: file, line: line)
}

/// The recognizer's `index`th source, once its job has started reading it.
@MainActor
func startedSource(_ recognizer: ScriptedRecognizer, _ index: Int, file: StaticString = #filePath,
                   line: UInt = #line) async throws -> ControlledSource {
    await waitUntil("source \(index) is read", file: file, line: line) { (recognizer.source(index)?.startCount ?? 0) > 0 }
    return try XCTUnwrap(recognizer.source(index), file: file, line: line)
}

/// The translator's `index`th source, once its job has started reading it.
@MainActor
func startedTranslation(_ translator: ScriptedTranslator, _ index: Int, file: StaticString = #filePath,
                        line: UInt = #line) async throws -> ControlledSource {
    await waitUntil("translation \(index) is read", file: file, line: line) {
        (translator.request(index)?.generation.startCount ?? 0) > 0
    }
    return try XCTUnwrap(translator.request(index)?.generation, file: file, line: line)
}
