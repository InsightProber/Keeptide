import AppKit
import SwiftUI
import XCTest
@testable import Keeptide

/// The Prompts sheet's model: what is written for each task, what to know of it, which prompts Done keeps, and what a
/// request made with them would say. Preferences are a suite of each test's own; nothing is sent anywhere.
@MainActor
final class PromptsEditorTests: XCTestCase {
    private let english = Locale.Language(identifier: "en")
    private let french = Locale.Language(identifier: "fr")
    private let japanese = Locale.Language(identifier: "ja")

    private func preferences() throws -> UserDefaults {
        let suiteName = "PromptsEditorTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        return try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    private func editor(_ defaults: UserDefaults, preferred: [Locale.Language]? = nil) -> PromptsEditor {
        PromptsEditor(store: PromptStore(defaults: defaults), preferredLanguages: preferred ?? [english])
    }

    func testWhatIsWrittenStartsAsThePromptsInUse() throws {
        let defaults = try preferences()
        try PromptStore(defaults: defaults).save("Into {target_language}, please.", for: .translation)

        let editor = editor(defaults)

        XCTAssertEqual(editor.drafts[.translation], "Into {target_language}, please.")
        XCTAssertEqual(editor.drafts[.textRecognition], PromptTask.textRecognition.defaultPrompt)
        XCTAssertFalse(editor.isDefault(for: .translation))
        XCTAssertTrue(editor.isDefault(for: .textRecognition))
    }

    func testDoneKeepsOnlyThePromptsThatChanged() throws {
        let defaults = try preferences()
        let store = PromptStore(defaults: defaults)
        let editor = editor(defaults)
        // Changed elsewhere while the sheet is open; the sheet didn't change it.
        try store.save("Read every word.", for: .textRecognition)

        editor.drafts[.translation] = "  Into {target_language}.  "
        try editor.save()

        XCTAssertEqual(store.prompt(for: .translation), "Into {target_language}.", "Without the spaces around it")
        XCTAssertEqual(store.prompt(for: .textRecognition), "Read every word.", "Left as it is")
    }

    func testABlankPromptOrTheDefaultsOwnWordsAreTheDefault() throws {
        let defaults = try preferences()
        let store = PromptStore(defaults: defaults)
        try store.save("Into {target_language}.", for: .translation)
        try store.save("Read every word.", for: .textRecognition)
        let editor = editor(defaults)

        editor.drafts[.translation] = " \n "
        editor.drafts[.textRecognition] = PromptTask.textRecognition.defaultPrompt + "\n"
        XCTAssertTrue(editor.isDefault(for: .translation))
        XCTAssertTrue(editor.isDefault(for: .textRecognition))
        try editor.save()

        XCTAssertTrue(store.usesDefault(for: .translation))
        XCTAssertTrue(store.usesDefault(for: .textRecognition))
        XCTAssertNil(defaults.object(forKey: "translation.prompt"), "So that a better default later reaches it")
    }

    func testRestoreDefaultWritesTheDefaultForDoneToKeep() throws {
        let defaults = try preferences()
        let store = PromptStore(defaults: defaults)
        try store.save("Into {target_language}.", for: .translation)
        let editor = editor(defaults)

        editor.restoreDefault(for: .translation)

        XCTAssertEqual(editor.drafts[.translation], PromptTask.translation.defaultPrompt)
        XCTAssertTrue(editor.isDefault(for: .translation))
        XCTAssertFalse(store.usesDefault(for: .translation), "Not before Done")
        try editor.save()
        XCTAssertTrue(store.usesDefault(for: .translation))
    }

    func testAClearedPromptCanGetTheDefaultsWordsBack() throws {
        let editor = editor(try preferences())

        editor.drafts[.translation] = ""

        XCTAssertTrue(editor.isDefault(for: .translation), "Kept as the default")
        XCTAssertTrue(editor.canRestoreDefault(for: .translation), "To start again from the default's words")
        XCTAssertFalse(editor.canRestoreDefault(for: .textRecognition), "Its words are the default's already")
        editor.restoreDefault(for: .translation)
        XCTAssertFalse(editor.canRestoreDefault(for: .translation))
    }

    func testWhatToKnowOfAPromptIsSaidAsItIsWritten() throws {
        let editor = editor(try preferences())

        editor.drafts[.translation] = "Translate it into {language}."
        editor.drafts[.textRecognition] = "Read it in {preferred_languages}."

        XCTAssertEqual(editor.problems(for: .translation), [.missingTargetLanguage, .unfilled(["{language}"])])
        XCTAssertEqual(editor.problems(for: .textRecognition), [])
        XCTAssertTrue(editor.canSave, "What is said doesn't keep a prompt from being kept")
    }

    func testAPromptTooLongIsntKeptAndNeitherIsAnythingElse() throws {
        let defaults = try preferences()
        let store = PromptStore(defaults: defaults)
        let editor = editor(defaults)

        editor.drafts[.translation] = "Into {target_language}."
        editor.drafts[.textRecognition] = String(repeating: "a", count: PromptStore.longest + 1)

        XCTAssertEqual(editor.problems(for: .textRecognition), [.tooLong])
        XCTAssertFalse(editor.canSave)
        XCTAssertThrowsError(try editor.save())
        XCTAssertTrue(store.usesDefault(for: .translation), "Nothing is kept")
        editor.drafts[.textRecognition] = String(repeating: "a", count: PromptStore.longest)
        XCTAssertTrue(editor.canSave, "Up to the longest a prompt can be")
    }

    func testTheExampleIsTheRequestThePromptAsWrittenWouldMake() throws {
        let editor = editor(try preferences(), preferred: [japanese, english])
        editor.drafts[.translation] = "Into {target_language}, from {source_language}."

        let translation = editor.example(for: .translation)
        let recognition = editor.example(for: .textRecognition)

        let (languages, text) = PromptsEditor.exampleLanguages(target: nil, preferred: [japanese, english])
        XCTAssertEqual(translation.instructions,
                       PromptTask.translation.instructions(from: "Into {target_language}, from {source_language}.",
                                                           languages: languages))
        XCTAssertTrue(translation.instructions.hasPrefix("Into Japanese, from French."), translation.instructions)
        XCTAssertTrue(translation.instructions.hasSuffix(PromptTask.translation.guardrail))
        XCTAssertEqual(translation.message, text, "The clip, as a message of its own")
        XCTAssertEqual(recognition.instructions,
                       PromptTask.textRecognition.instructions(from: PromptTask.textRecognition.defaultPrompt,
                                                               languages: languages))
        XCTAssertEqual(recognition.message, "The image, re-encoded on this Mac as PNG or JPEG.")
    }

    func testABlankPromptsExampleIsTheDefaults() throws {
        let editor = editor(try preferences())
        editor.drafts[.translation] = "   "

        let languages = PromptsEditor.exampleLanguages(target: nil, preferred: [english]).languages
        XCTAssertEqual(editor.example(for: .translation).instructions,
                       PromptTask.translation.instructions(from: PromptTask.translation.defaultPrompt,
                                                           languages: languages))
    }

    func testTheExampleTranslatesIntoTheLanguageTranslationsAreMadeIn() throws {
        let editor = PromptsEditor(store: PromptStore(defaults: try preferences()), preferredLanguages: [english],
                                   target: japanese)
        editor.drafts[.translation] = "Into {target_language}."

        XCTAssertTrue(editor.example(for: .translation).instructions.hasPrefix("Into Japanese."))
        let intoFrench = PromptsEditor.exampleLanguages(target: french, preferred: [english])
        XCTAssertEqual(intoFrench.languages.target, french)
        XCTAssertEqual(intoFrench.languages.source, english, "Not French into French")
    }

    func testTheExampleTranslatesFromAnotherLanguageThanTheMacs() {
        let intoEnglish = PromptsEditor.exampleLanguages(target: nil, preferred: [english, japanese])
        XCTAssertEqual(intoEnglish.languages.source, french)
        XCTAssertEqual(intoEnglish.languages.target, english)
        XCTAssertEqual(intoEnglish.languages.preferred, [english, japanese])
        XCTAssertEqual(intoEnglish.text, "Où se trouve la gare la plus proche ?")

        let intoFrench = PromptsEditor.exampleLanguages(target: nil, preferred: [Locale.Language(identifier: "fr-CA")])
        XCTAssertEqual(intoFrench.languages.source, english, "Not French into French")
        XCTAssertEqual(intoFrench.text, "Where is the nearest train station?")

        XCTAssertEqual(PromptsEditor.exampleLanguages(target: nil, preferred: []).languages.target, english)
    }

    // MARK: The sheets

    func testTheSheetSaysWhatThePromptsAreForAndWhatKeeptideAddsToThem() throws {
        let editor = editor(try preferences())
        editor.drafts[.translation] = "Translate it into {language}."
        let (hosting, window, status) = AccessibilityTree.host(PromptsSheet(model: editor),
                                                                size: NSSize(width: 560, height: 900))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func identified(_ identifier: String) -> NSObject? { AccessibilityTree.identified(identifier, in: elements()) }
        func reads(_ text: String) -> Bool { elements().contains(where: AccessibilityTree.reads(text)) }
        let built = AccessibilityTree.waitUntil { identified("TranslationPrompt") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertTrue(reads("on this Mac don't use prompts"), described)
        XCTAssertTrue(reads("with what quick access and the library send them"), "What the prompts go with is said")
        let translation = try XCTUnwrap(identified("TranslationPrompt"), described)
        XCTAssertEqual(AccessibilityTree.name(of: translation), "Translation prompt", described)
        XCTAssertEqual(AccessibilityTree.attribute(of: translation, "accessibilityValue") as? String,
                       "Translate it into {language}.")
        let recognition = try XCTUnwrap(identified("TextRecognitionPrompt"), described)
        XCTAssertEqual(AccessibilityTree.name(of: recognition), "Text recognition prompt", described)
        XCTAssertTrue(reads("Keeptide fills {source_language} and {target_language}"), described)
        XCTAssertTrue(reads("Keeptide fills {preferred_languages}"), described)
        XCTAssertTrue(reads(PromptTask.translation.guardrail), "The line Keeptide adds, which can't be changed")
        XCTAssertTrue(reads(PromptTask.textRecognition.guardrail), described)
        XCTAssertTrue(reads(PromptProblem.missingTargetLanguage.message), described)
        XCTAssertTrue(reads(PromptProblem.unfilled(["{language}"]).message), described)
        XCTAssertTrue(AccessibilityTree.isEnabled(try XCTUnwrap(identified("RestoreDefault-translation"))))
        XCTAssertFalse(AccessibilityTree.isEnabled(try XCTUnwrap(identified("RestoreDefault-textRecognition"))),
                       "Nothing to restore")
        XCTAssertTrue(AccessibilityTree.isEnabled(try XCTUnwrap(identified("PromptsDoneButton"))))

        AccessibilityTree.press(try XCTUnwrap(identified("ShowExampleRequestButton"), described))
        XCTAssertTrue(editor.showsExample)
    }

    func testAClearedPromptIsSaidToUseTheDefault() throws {
        let editor = editor(try preferences())
        editor.drafts[.translation] = "  "
        let (hosting, window, status) = AccessibilityTree.host(PromptsSheet(model: editor),
                                                                size: NSSize(width: 560, height: 900))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        let built = AccessibilityTree.waitUntil {
            AccessibilityTree.identified("RestoreDefault-translation", in: elements()) != nil
        }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertTrue(elements().contains(where: AccessibilityTree.reads("A blank prompt uses the default.")),
                      described)
        XCTAssertTrue(AccessibilityTree.isEnabled(try XCTUnwrap(
            AccessibilityTree.identified("RestoreDefault-translation", in: elements()), described)))
    }

    func testThePromptsArentCorrectedAsTheyAreTyped() throws {
        let editor = editor(try preferences())
        let (hosting, window, _) = AccessibilityTree.host(PromptsSheet(model: editor),
                                                          size: NSSize(width: 560, height: 900))
        defer { window.close() }
        func textViews(in view: NSView) -> [NSTextView] {
            ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(textViews)
        }
        XCTAssertTrue(AccessibilityTree.waitUntil { textViews(in: hosting).filter(\.isEditable).count == 2 })

        XCTAssertEqual(textViews(in: hosting).filter(\.isEditable).count, 2, "The two prompts' editors")
        for textView in textViews(in: hosting) where textView.isEditable {
            XCTAssertFalse(textView.isAutomaticSpellingCorrectionEnabled, "So that {target_language} stays as written")
        }
    }

    func testDoneWaitsWhileAPromptIsTooLongAndSaysWhy() throws {
        let editor = editor(try preferences())
        editor.drafts[.textRecognition] = String(repeating: "a", count: PromptStore.longest + 1)
        let (hosting, window, status) = AccessibilityTree.host(PromptsSheet(model: editor),
                                                                size: NSSize(width: 560, height: 900))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        let built = AccessibilityTree.waitUntil {
            AccessibilityTree.identified("PromptsDoneButton", in: elements()) != nil
        }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertFalse(AccessibilityTree.isEnabled(try XCTUnwrap(
            AccessibilityTree.identified("PromptsDoneButton", in: elements()), described)))
        XCTAssertTrue(elements().contains(where: AccessibilityTree.reads(PromptProblem.tooLong.message)), described)
    }

    func testTheExampleRequestShowsEachTasksInstructionsAndMessage() throws {
        let editor = editor(try preferences(), preferred: [english])
        let (hosting, window, status) = AccessibilityTree.host(PromptExampleSheet(model: editor),
                                                                size: NSSize(width: 560, height: 900))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func reads(_ text: String) -> Bool { elements().contains(where: AccessibilityTree.reads(text)) }
        let built = AccessibilityTree.waitUntil { reads("Où se trouve la gare la plus proche ?") }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertTrue(reads(editor.example(for: .translation).instructions), described)
        XCTAssertTrue(reads(editor.example(for: .textRecognition).instructions), described)
        XCTAssertTrue(reads("The image, re-encoded on this Mac as PNG or JPEG."), described)
        XCTAssertTrue(reads("Nothing is sent from here"), described)
        // With no cloud model chosen, each task says it is done on this Mac, and there is no one request for an image.
        XCTAssertTrue(reads("Done on this Mac, which uses no prompt and sends nothing."), described)
        XCTAssertFalse(reads("Translation of the Text in an Image"), described)
        XCTAssertFalse(reads("Output limit"), described)
    }

    func testTheExampleRequestShowsTheModelAndHowItIsAsked() throws {
        let editor = PromptsEditor(store: PromptStore(defaults: try preferences()), preferredLanguages: [english],
                                   destinations: { [haiku] _ in .success(haiku) })
        let (hosting, window, status) = AccessibilityTree.host(PromptExampleSheet(model: editor),
                                                                size: NSSize(width: 560, height: 1_200))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func reads(_ text: String) -> Bool { elements().contains(where: AccessibilityTree.reads(text)) }
        let built = AccessibilityTree.waitUntil { reads("Claude Haiku 5.5 (claude-haiku-5-5)") }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertTrue(reads("Output limit"), described)
        XCTAssertTrue(reads("8,192 tokens"), described)
        XCTAssertTrue(reads(PromptExampleSheet.words(for: ModelRequest.Effort.low)), described)
        XCTAssertTrue(reads(PromptExampleSheet.words(for: ModelRequest.Thinking.disabled)), described)
        XCTAssertFalse(reads("Done on this Mac"), described)
        // A cloud model reads images, and another translates them reading them too: the one request that does both.
        XCTAssertTrue(reads("Translation of the Text in an Image"), described)
        XCTAssertTrue(reads("in one request"), described)
        XCTAssertTrue(reads(try XCTUnwrap(editor.imageTranslationExample).instructions), described)
    }

    func testTheExampleRequestSaysWhyNothingWouldBeSent() throws {
        let editor = PromptsEditor(store: PromptStore(defaults: try preferences()), preferredLanguages: [english],
                                   destinations: { _ in .failure(Self.noKey) })
        let (hosting, window, status) = AccessibilityTree.host(PromptExampleSheet(model: editor),
                                                                size: NSSize(width: 560, height: 900))
        defer { window.close() }
        func elements() -> [NSObject] { AccessibilityTree.elements(in: hosting) }
        func reads(_ text: String) -> Bool { elements().contains(where: AccessibilityTree.reads(text)) }
        let built = AccessibilityTree.waitUntil { reads(Self.noKey.message) }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        let described = describe(elements())

        XCTAssertTrue(reads("A request can't go to the cloud provider chosen for this now, so nothing would be sent."),
                      described)
        XCTAssertTrue(reads(Self.noKey.message), "Why, as a request would say it: " + described)
        XCTAssertTrue(reads(editor.example(for: .translation).instructions), described)
        XCTAssertFalse(reads("Output limit"), described)
        XCTAssertFalse(reads("Done on this Mac"), described)
    }

    func testTheExampleSaysEachSettingInWords() {
        XCTAssertEqual(PromptExampleSheet.words(for: ModelRequest.Thinking.adaptive), "As the model needs")
        XCTAssertEqual(PromptExampleSheet.words(for: ModelRequest.Thinking.disabled), "Off")
        XCTAssertEqual(PromptExampleSheet.words(for: ModelRequest.Thinking.betweenTools), "Off")
        let efforts: [ModelRequest.Effort] = [.noReasoning, .minimal, .low, .medium, .high, .xhigh, .max]
        XCTAssertEqual(efforts.map { PromptExampleSheet.words(for: $0) },
                       ["No reasoning", "Minimal", "Low", "Medium", "High", "Extra high", "Maximum"])
        // A model is named with its identifier, unless that is all its name is, as for one added by hand.
        XCTAssertEqual(PromptExampleSheet.title(of: .init(name: "Claude Haiku 5.5", id: "claude-haiku-5-5",
                                                          maxOutputTokens: 1, thinking: nil, effort: nil)),
                       "Claude Haiku 5.5 (claude-haiku-5-5)")
        XCTAssertEqual(PromptExampleSheet.title(of: .init(name: "gpt-6-nova", id: "gpt-6-nova", maxOutputTokens: 1,
                                                          thinking: nil, effort: nil)), "gpt-6-nova")
    }

    // MARK: Where an example goes

    /// Models chosen for the tasks, as Settings › AI offers them, made up for the tests.
    private let haiku = CatalogModel(provider: .anthropic, id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5",
                                     readsImages: true, thinking: .disabled, effort: .low, outputLimit: 8_192)
    private let luna = CatalogModel(provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna",
                                    readsImages: false, effort: .medium, outputLimit: 16_384)
    /// Why a request can't go to the cloud model chosen, as a request would say it.
    private static let noKey = GenerationError(kind: .keyUnavailable,
                                               message: "Add an API key for Anthropic in Settings › AI.")

    func testEachExampleIsTheRequestTheModelChosenForItsTaskWouldBeSent() throws {
        let preferred = [japanese, english]
        let editor = PromptsEditor(store: PromptStore(defaults: try preferences()), preferredLanguages: preferred,
                                   destinations: { [haiku, luna] task in .success(task == .translate ? haiku : luna) })
        editor.drafts[.translation] = "Into {target_language}, from {source_language}."
        editor.drafts[.textRecognition] = "Read it all, in {preferred_languages}."

        let (languages, text) = PromptsEditor.exampleLanguages(target: nil, preferred: preferred)
        let written = CloudPrompts(textRecognition: "Read it all, in {preferred_languages}.",
                                   translation: "Into {target_language}, from {source_language}.")
        let translation = editor.example(for: .translation)
        XCTAssertEqual(translation, PromptsEditor.Example(
            CloudRequests(model: haiku, prompts: written, preferredLanguages: preferred)
                .translation(of: text, from: languages.source, to: languages.target)))
        XCTAssertEqual(translation.destination, .model(PromptsEditor.Example.Model(
            name: "Claude Haiku 5.5", id: "claude-haiku-5-5", maxOutputTokens: 8_192, thinking: .disabled,
            effort: .low)))
        XCTAssertTrue(translation.instructions.hasPrefix("Into Japanese, from French."), translation.instructions)
        XCTAssertEqual(translation.message, text, "The clip, as a message of its own")

        let recognition = editor.example(for: .textRecognition)
        XCTAssertEqual(recognition.destination, .model(PromptsEditor.Example.Model(
            name: "GPT-6 Luna", id: "gpt-6-luna", maxOutputTokens: 16_384, thinking: nil, effort: .medium)))
        XCTAssertEqual(recognition.instructions,
                       CloudRequests.textRecognitionInstructions(from: written.textRecognition, preferred: preferred,
                                                                 keepingLineBreaks: true))
        XCTAssertTrue(recognition.instructions.hasPrefix("Read it all, in "), recognition.instructions)
        XCTAssertEqual(recognition.message, "The image, re-encoded on this Mac as PNG or JPEG.")
    }

    func testATaskDoneOnThisMacShowsItsInstructionsAndThatNothingIsSent() throws {
        let editor = PromptsEditor(store: PromptStore(defaults: try preferences()), preferredLanguages: [english],
                                   destinations: { [haiku] task in .success(task == .translate ? haiku : nil) })

        guard case .model(let model) = editor.example(for: .translation).destination else {
            return XCTFail("Translation goes to the model chosen for it")
        }
        XCTAssertEqual(model.id, "claude-haiku-5-5")
        let recognition = editor.example(for: .textRecognition)
        XCTAssertEqual(recognition.destination, .onThisMac, "Text recognition is done on this Mac")
        XCTAssertEqual(recognition.instructions,
                       CloudRequests.textRecognitionInstructions(from: PromptTask.textRecognition.defaultPrompt,
                                                                 preferred: [english], keepingLineBreaks: true))
    }

    func testACloudModelARequestCantGoToSaysWhyAndNotThisMac() throws {
        let editor = PromptsEditor(store: PromptStore(defaults: try preferences()), preferredLanguages: [english],
                                   destinations: { _ in .failure(Self.noKey) })

        let translation = editor.example(for: .translation)
        XCTAssertEqual(translation.destination, .unavailable("Add an API key for Anthropic in Settings › AI."))
        let (languages, text) = PromptsEditor.exampleLanguages(target: nil, preferred: [english])
        XCTAssertEqual(translation.instructions,
                       CloudRequests.translationInstructions(from: PromptTask.translation.defaultPrompt,
                                                             source: languages.source, target: languages.target,
                                                             preferred: [english]))
        XCTAssertEqual(translation.message, text)
        XCTAssertEqual(editor.example(for: .textRecognition).destination,
                       .unavailable("Add an API key for Anthropic in Settings › AI."))
    }

    func testTheTextInAnImageIsAskedForAsSettingsLaysItOut() throws {
        let defaults = try preferences()
        let choices: [@MainActor (DerivedTextOperation) -> Result<CatalogModel?, GenerationError>] = [
            { _ in .success(nil) }, { [haiku] _ in .success(haiku) }, { _ in .failure(Self.noKey) },
        ]
        for destinations in choices {
            let paragraphs = PromptsEditor(store: PromptStore(defaults: defaults), preferredLanguages: [english],
                                           keepsLineBreaks: false, destinations: destinations)
            XCTAssertTrue(paragraphs.example(for: .textRecognition).instructions
                .hasSuffix("\n\n" + CloudRequests.joiningLines))
            let lines = PromptsEditor(store: PromptStore(defaults: defaults), preferredLanguages: [english],
                                      keepsLineBreaks: true, destinations: destinations)
            XCTAssertFalse(lines.example(for: .textRecognition).instructions.contains(CloudRequests.joiningLines))
        }
    }

    func testAnImageIsReadAndTranslatedInOneRequestOnlyWhereACloudModelReadsItAndTheTranslatorReadsImages() throws {
        let defaults = try preferences()
        func editor(translate: Result<CatalogModel?, GenerationError>,
                    extractText: Result<CatalogModel?, GenerationError>) -> PromptsEditor {
            PromptsEditor(store: PromptStore(defaults: defaults), preferredLanguages: [english], target: japanese,
                          keepsLineBreaks: false,
                          destinations: { $0 == .translate ? translate : extractText })
        }

        let example = try XCTUnwrap(editor(translate: .success(haiku), extractText: .success(luna))
            .imageTranslationExample)
        let written = CloudPrompts(textRecognition: PromptTask.textRecognition.defaultPrompt,
                                   translation: PromptTask.translation.defaultPrompt)
        XCTAssertEqual(example, PromptsEditor.Example(
            CloudRequests(model: haiku, prompts: written, preferredLanguages: [english])
                .imageTranslation(of: .image(Data(), mediaType: "image/png"), to: japanese, keepingLineBreaks: false)))
        XCTAssertEqual(example.message, "The image, re-encoded on this Mac as PNG or JPEG.")
        XCTAssertTrue(example.instructions.hasSuffix(CloudRequests.joiningLines), "Laid out as Settings says")
        // A cloud model chosen to read images that can't be reached now leaves the image to the translator.
        XCTAssertNotNil(editor(translate: .success(haiku), extractText: .failure(Self.noKey)).imageTranslationExample)

        // Read first on this Mac, and only its text translated: no one request.
        XCTAssertNil(editor(translate: .success(haiku), extractText: .success(nil)).imageTranslationExample)
        // A translator that reads no images, translates on this Mac, or can't be reached reads none.
        XCTAssertNil(editor(translate: .success(luna), extractText: .success(haiku)).imageTranslationExample)
        XCTAssertNil(editor(translate: .success(nil), extractText: .success(haiku)).imageTranslationExample)
        XCTAssertNil(editor(translate: .failure(Self.noKey), extractText: .success(haiku)).imageTranslationExample)
    }

    private func describe(_ elements: [NSObject]) -> String {
        elements.map {
            let role = AccessibilityTree.role(of: $0)?.rawValue ?? "?"
            let value = AccessibilityTree.attribute(of: $0, "accessibilityValue") ?? ""
            return "\(role) \(AccessibilityTree.name(of: $0) ?? "") \(value)"
        }.joined(separator: "; ")
    }
}
