import Foundation
import SwiftUI
import Translation

/// Translates on this Mac with Apple's Translation, after Natural Language has told the text's languages.
struct OnDeviceTranslationEngine: TranslationEngine {
    let tier = EngineTier.onThisMac
    var translator: any PairTranslator = SystemTranslator()

    func supportedLanguages() async -> [Locale.Language] { await translator.supportedLanguages() }

    func status(of pair: TranslationPair) async -> TranslationPairStatus { await translator.status(of: pair) }

    func translate(_ text: @escaping @Sendable () async throws -> String, from source: Locale.Language?,
                   to target: Locale.Language) -> any GenerationSource {
        TranslationSource(info: GenerationInfo(engine: GenerationInfo.onThisMac, model: "Translation"), source: source,
                          target: target, translator: translator, text: text)
    }

    func askToDownloadLanguages(in session: TranslationSession) async {
        // It returns once the person answers, whether they downloaded or not, and at once, without asking, where the
        // languages are downloaded or downloading. It says nothing of which. Where the system can't ask, it throws,
        // and nothing shows: the pair is read again all the same, and the column goes on saying what it needs.
        try? await session.prepareTranslation()
    }
}

/// Apple's Translation, for the languages downloaded on this Mac. It never downloads anything: that asks the person,
/// in the system's own sheet.
struct SystemTranslator: PairTranslator {
    func supportedLanguages() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    /// The status the system reports. A language can go between this and the translation, so a translation still
    /// handles one found missing.
    func status(of pair: TranslationPair) async -> TranslationPairStatus {
        switch await LanguageAvailability().status(from: pair.source, to: pair.target) {
        case .installed: .installed
        case .supported: .needsDownload
        case .unsupported: .unsupported
        @unknown default: .unsupported
        }
    }

    /// One session translates the paragraphs one at a time, so each goes out as soon as it is done. A paragraph with
    /// nothing in it to translate, such as one of emoji, stays as it is. A stop ends the stream at once and sends no
    /// more paragraphs; the one under way finishes in the system all the same (measured on macOS 27: neither task
    /// cancellation nor `TranslationSession.cancel()` shortens it), so a translation asked for next waits for it.
    func translate(_ paragraphs: [String], _ pair: TranslationPair) -> AsyncThrowingStream<String, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self, throwing: (any Error).self)
        let work = Task {
            do {
                let session = TranslationSession(installedSource: pair.source, target: pair.target)
                for paragraph in paragraphs {
                    try Task.checkCancellation()
                    do {
                        continuation.yield(try await session.translate(paragraph).targetText)
                    } catch where TranslationError.nothingToTranslate ~= error {
                        continuation.yield(paragraph)
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? CancellationError() : Self.error(for: error))
            }
        }
        continuation.onTermination = { _ in work.cancel() }
        return stream
    }

    /// Translation's errors in Keeptide's terms.
    static func error(for error: any Error) -> any Error {
        if error is CancellationError || TranslationError.alreadyCancelled ~= error { return CancellationError() }
        if TranslationError.notInstalled ~= error { return PairTranslationError.notDownloaded }
        if TranslationError.unsupportedLanguagePairing ~= error || TranslationError.unsupportedSourceLanguage ~= error
            || TranslationError.unsupportedTargetLanguage ~= error {
            return PairTranslationError.unsupported
        }
        if TranslationError.unableToIdentifyLanguage ~= error { return PairTranslationError.languageUnknown }
        return PairTranslationError.failed
    }
}

/// A request to download the languages a translation on this Mac needs. The engine that translates on this Mac asks
/// the person, through the system's own sheet over the window of the view that runs the request
/// (`languageDownload(_:ended:)`), and the request ends once they answer: whether or not they downloaded, and with the
/// languages perhaps still downloading in the background. So what the pair needs is read again after.
@MainActor
final class LanguageDownload {
    let pair: TranslationPair
    /// What the view's translation task is given. A request for the pair of the one before it changes it, so that the
    /// system asks again.
    let configuration: TranslationSession.Configuration
    /// The engine that asks: the one that translates on this Mac.
    let engine: any TranslationEngine
    /// Whether the engine asked: a view that shows again with the request doesn't ask again.
    private var hasAsked = false

    /// A request for `pair` that `engine` asks, after `previous`, the request still under way, if any, which it
    /// replaces.
    init(_ pair: TranslationPair, after previous: LanguageDownload?, asking engine: any TranslationEngine) {
        self.pair = pair
        self.engine = engine
        if let previous, previous.pair == pair {
            var configuration = previous.configuration
            configuration.invalidate()
            self.configuration = configuration
        } else {
            configuration = TranslationSession.Configuration(source: pair.source, target: pair.target)
        }
    }

    /// Whether to ask now: only the first time.
    fileprivate func beginsAsking() -> Bool {
        defer { hasAsked = true }
        return !hasAsked
    }
}

extension View {
    /// Runs `download`, where there is one: its engine asks the person to download its languages, in a sheet over
    /// this view's window, and `ended` hears once they have answered. A request that another replaces ends unheard.
    /// So may one whose view goes away while the system asks: the system may then never answer, so nothing waits for
    /// it, and the view, shown again, doesn't ask again.
    func languageDownload(_ download: LanguageDownload?,
                          ended: @escaping @MainActor @Sendable (LanguageDownload) -> Void) -> some View {
        // The session stays with the task it is given to, off the main actor.
        translationTask(download?.configuration) { @Sendable session in
            guard let download, await download.beginsAsking() else { return }
            await download.engine.askToDownloadLanguages(in: session)
            guard !Task.isCancelled else { return }
            await ended(download)
        }
    }
}
