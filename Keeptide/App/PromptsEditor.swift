import Foundation
import Observation

/// The Prompts sheet: each task's prompt as a person rewrites it, what they should know of it as they write, and what
/// a request made with it would say. What is written is kept only with Done, and then only the prompts that changed.
@MainActor @Observable
final class PromptsEditor: Identifiable {
    /// What a request made with a prompt says, with made-up content: the model it goes to and how it is asked, the
    /// instructions, and then the clip, which is sent as a message of its own.
    struct Example: Equatable {
        /// Where the request goes, as Settings chose for the task.
        let destination: Destination
        let instructions: String
        let message: String

        /// Where an example's request goes, as Settings chose for its task.
        enum Destination: Equatable {
            /// This Mac, which uses no prompt and sends nothing.
            case onThisMac
            /// The cloud model chosen, as the request goes to it.
            case model(Model)
            /// A cloud model a request can't go to now, and why, as a request would say it: nothing is sent.
            case unavailable(String)
        }

        /// A model as a request goes to it: its name and identifier, and what the request asks of it.
        struct Model: Equatable {
            let name: String
            let id: String
            let maxOutputTokens: Int
            /// Nil leaves it to the model.
            let thinking: ModelRequest.Thinking?
            /// Nil leaves it to the model.
            let effort: ModelRequest.Effort?
        }

        init(destination: Destination, instructions: String, message: String) {
            self.destination = destination
            self.instructions = instructions
            self.message = message
        }

        /// The example of `request`: the model it goes to and how, its instructions, and the clip it sends.
        init(_ request: ModelRequest) {
            let message = switch request.input {
            case .text(let text): text
            case .image: PromptsEditor.imageMessage
            }
            self.init(destination: .model(Model(name: request.modelName, id: request.model,
                                                maxOutputTokens: request.maxOutputTokens, thinking: request.thinking,
                                                effort: request.effort)),
                      instructions: request.instructions, message: message)
        }
    }

    /// What an example says is sent for an image.
    nonisolated static let imageMessage = "The image, re-encoded on this Mac as PNG or JPEG."

    /// What is written for each task, which starts as the prompt it uses.
    var drafts: [PromptTask: String]
    /// Whether the example request shows, over the sheet.
    var showsExample = false
    @ObservationIgnored private let store: PromptStore
    /// The prompts as they were when the sheet opened, to tell which changed.
    @ObservationIgnored private let kept: [PromptTask: String]
    @ObservationIgnored private let preferred: [Locale.Language]
    @ObservationIgnored private let target: Locale.Language?
    /// Whether the text in an image keeps its line breaks, as Settings says.
    @ObservationIgnored private let keepsLineBreaks: Bool
    /// Where each task's requests go, as Settings chose: nil for this Mac, the cloud model chosen, or why a request
    /// can't go to it (`RequestEngines.destination(for:)`).
    @ObservationIgnored
    private let destinations: @MainActor (DerivedTextOperation) -> Result<CatalogModel?, GenerationError>

    /// An editor for the prompts `store` keeps, whose examples name `preferredLanguages`, the Mac's, and translate
    /// into `target`, the language translations are made in, when it is known. Each example is the request its task's
    /// destination would be sent, with the text in an image laid out as `keepsLineBreaks` says.
    init(store: PromptStore, preferredLanguages: [Locale.Language], target: Locale.Language? = nil,
         keepsLineBreaks: Bool = true,
         destinations: @escaping @MainActor (DerivedTextOperation) -> Result<CatalogModel?, GenerationError>
             = { _ in .success(nil) }) {
        self.store = store
        preferred = preferredLanguages
        self.target = target
        self.keepsLineBreaks = keepsLineBreaks
        self.destinations = destinations
        let prompts = Dictionary(uniqueKeysWithValues: PromptTask.allCases.map { ($0, store.prompt(for: $0)) })
        kept = prompts
        drafts = prompts
    }

    /// What a person should know of `task`'s prompt as written.
    func problems(for task: PromptTask) -> [PromptProblem] {
        task.problems(in: drafts[task] ?? "")
    }

    /// Whether `task`'s prompt as written is its default, as a blank one is.
    func isDefault(for task: PromptTask) -> Bool {
        Self.own(drafts[task] ?? "", for: task) == nil
    }

    /// Whether Restore Default would change what is written: whatever isn't the default's words as they are, a blank
    /// prompt included, which is kept as the default but shows nothing to start again from.
    func canRestoreDefault(for task: PromptTask) -> Bool {
        drafts[task] != task.defaultPrompt
    }

    /// Writes `task`'s default prompt in place of what is written, as Restore Default does; Done keeps it.
    func restoreDefault(for task: PromptTask) {
        drafts[task] = task.defaultPrompt
    }

    /// Whether Done can keep what is written: no prompt is too long to be kept.
    var canSave: Bool {
        !PromptTask.allCases.contains { problems(for: $0).contains(.tooLong) }
    }

    /// Keeps each prompt that changed since the sheet opened, as Done does, and leaves the others as they are, even if
    /// something else changed them meanwhile. Nothing is kept if a prompt is too long.
    func save() throws {
        guard canSave else { throw PromptProblem.tooLong }
        for task in PromptTask.allCases
            where Self.own(drafts[task] ?? "", for: task) != Self.own(kept[task] ?? "", for: task) {
            try store.save(drafts[task] ?? "", for: task)
        }
    }

    /// What a request for `task` made with the prompts as written would say, with made-up content: the request the
    /// model Settings chose for the task would be sent, made as it is when a request goes. Where the task is done on
    /// this Mac, or the cloud model chosen can't be reached, the instructions a cloud model would be given, and that
    /// the task is done on this Mac, or why a request can't go.
    func example(for task: PromptTask) -> Example {
        let (languages, text) = Self.exampleLanguages(target: target, preferred: preferred)
        let written = written
        let operation: DerivedTextOperation = task == .translation ? .translate : .extractText
        let elsewhere: Example.Destination
        switch destinations(operation) {
        case .success(let model?):
            let requests = CloudRequests(model: model, prompts: written, preferredLanguages: preferred)
            let request = switch task {
            case .translation: requests.translation(of: text, from: languages.source, to: languages.target)
            case .textRecognition: requests.textRecognition(of: Self.exampleImage, keepingLineBreaks: keepsLineBreaks)
            }
            return Example(request)
        case .success(nil): elsewhere = .onThisMac
        case .failure(let reason): elsewhere = .unavailable(reason.message)
        }
        return switch task {
        case .translation:
            Example(destination: elsewhere, instructions: CloudRequests.translationInstructions(
                from: written.translation, source: languages.source, target: languages.target, preferred: preferred),
                    message: text)
        case .textRecognition:
            Example(destination: elsewhere, instructions: CloudRequests.textRecognitionInstructions(
                from: written.textRecognition, preferred: preferred, keepingLineBreaks: keepsLineBreaks),
                    message: Self.imageMessage)
        }
    }

    /// The request that reads the text in an image and translates it in one, made as it is when a request goes: where a
    /// cloud model is chosen to read images, even one that can't be reached now, and the model chosen for translation
    /// reads images too. Nil where the image is read first, on this Mac or by a model of its own. These are the routes
    /// `DerivedTextCoordinator.readingAndTranslating(with:_:)` takes: a change there is a change here.
    var imageTranslationExample: Example? {
        guard case .success(let model?) = destinations(.translate), model.readsImages == true else { return nil }
        if case .success(nil) = destinations(.extractText) { return nil }
        let (languages, _) = Self.exampleLanguages(target: target, preferred: preferred)
        let requests = CloudRequests(model: model, prompts: written, preferredLanguages: preferred)
        return Example(requests.imageTranslation(of: Self.exampleImage, to: languages.target,
                                                 keepingLineBreaks: keepsLineBreaks))
    }

    /// The prompts as written, as a request would use them: each the person's own, or its default where it is blank.
    private var written: CloudPrompts {
        CloudPrompts(textRecognition: Self.own(drafts[.textRecognition] ?? "", for: .textRecognition)
                         ?? PromptTask.textRecognition.defaultPrompt,
                     translation: Self.own(drafts[.translation] ?? "", for: .translation)
                         ?? PromptTask.translation.defaultPrompt)
    }

    /// An image as an example sends it: nothing, as the example says only what would go.
    private static let exampleImage = ModelRequest.Input.image(Data(), mediaType: "image/png")

    /// The languages an example names, and the made-up clip it translates: French into `given`, the language
    /// translations are made in, or else the Mac's first language, or English when that is French.
    static func exampleLanguages(target given: Locale.Language?,
                                 preferred: [Locale.Language]) -> (languages: PromptLanguages, text: String) {
        let english = Locale.Language(identifier: "en")
        let target = given ?? preferred.first ?? english
        let intoFrench = target.languageCode == Locale.Language(identifier: "fr").languageCode
        let source = intoFrench ? english : Locale.Language(identifier: "fr")
        let text = intoFrench ? "Where is the nearest train station?" : "Où se trouve la gare la plus proche ?"
        return (PromptLanguages(source: source, target: target, preferred: preferred), text)
    }

    /// `text` as a prompt of a person's own for `task`, without the spaces around it, or nil for the default: nothing,
    /// or the default's own words, as the prompts are kept.
    private static func own(_ text: String, for task: PromptTask) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == task.defaultPrompt ? nil : trimmed
    }
}
