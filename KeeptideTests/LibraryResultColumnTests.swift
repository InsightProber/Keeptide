import AppKit
import Carbon.HIToolbox
import XCTest
@testable import Keeptide

/// The text recognized in an image, beside the image in the Library's detail.
@MainActor
final class LibraryResultColumnTests: XCTestCase {
    private let info = GenerationInfo(engine: "On this Mac", model: "test")

    func testExtractingTextOpensTheColumnAndRecognizesTheImageOnce() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let recorder = Recorder()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, keepsLineBreaks: false, recorder: recorder)
        })
        XCTAssertNil(column.ref)
        XCTAssertNil(column.textColumn)

        column.showText(image)

        XCTAssertEqual(column.ref, image)
        XCTAssertEqual(column.textColumn, .loading)
        // Said once the column has read what it shows.
        XCTAssertEqual(recorder.said, [])
        let engine = try await started(recognizer, 0)
        await waitUntil("the column is said") { !recorder.said.isEmpty }
        XCTAssertEqual(recorder.said, ["Text in Image, on this Mac"])
        // In the layout Settings chooses.
        XCTAssertEqual(recognizer.layouts, [false])
        guard case .recognizing = column.textColumn else { return XCTFail("\(String(describing: column.textColumn))") }
        engine.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the text is made") {
            column.textColumn == .text("Quarterly plan", keepsLineBreaks: false, status: .complete)
        }
        XCTAssertEqual(column.text, "Quarterly plan")

        // Shown again, what was made shows: nothing is recognized again, and nothing is said again.
        column.showText(image)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [false])
        XCTAssertEqual(column.textColumn, .text("Quarterly plan", keepsLineBreaks: false, status: .complete))
        XCTAssertEqual(recorder.said, ["Text in Image, on this Mac"])
    }

    func testTheColumnAnswersAQuestionQuickAccessAsksAboutItsItem() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let suiteName = "LibraryResultColumnTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                              list: ProvidersStandIn().list)
        _ = try await connections.keep(ProviderListing(key: APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd"),
                                                       provider: .anthropic, models: [], listed: Date()))
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: SendConsent(preferences: preferences,
                                                                         connections: connections))
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        let cloud = SendingImageTranslator()

        // Quick access asks about the item the library shows.
        coordinator.translate(clip, to: Locale.Language(identifier: "fr"), using: cloud)

        await waitUntil("the library's column asks") {
            if case .asking? = column.translationColumn { return true }
            return false
        }
        XCTAssertTrue(column.keepsAnswer)
        column.setKeepsAnswer(false)
        column.answerQuestion(send: true)
        let source = try await startedTranslation(cloud.text, 0)
        XCTAssertTrue(preferences.needsAsking(before: .text, to: .anthropic), "Don't ask again was off")
        // The column names the cloud model making the translation.
        source.send(.started(GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5")), .delta("Plan"))
        await waitUntil("the model is named") { column.engine == .cloud("Claude Haiku 5.5") }
        source.send(.finished(.completed))
        await waitUntil("the translation is kept") {
            if case .saved? = coordinator.outcome(for: clip, operation: .translate) { return true }
            return false
        }
        XCTAssertEqual(column.engine, .cloud("Claude Haiku 5.5"), "As the translation kept names it")
    }

    // MARK: Cloud requests of the library's own

    private let region = GenerationError(kind: .regionUnavailable, message: "Anthropic isn't available in your region.")
    private let overloaded = GenerationError(kind: .overloaded, message: "Anthropic is busy. Try again in a moment.")

    func testTheLibrarysOwnTranslationGoesToTheEngineSettingsChose() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    consent: try await consent(answered: [.text]))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { .success($0 == .translate ? cloud : nil) })
        })

        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")

        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertNil(translator.request(0), "Nothing is translated on this Mac")
    }

    func testTheLibraryAsksBeforeARequestGoesAndNamesTheModelChosenForTheItem() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: try await consent(answered: []))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(nil) },
                          providerEngine: { _, _ in .success(cloud) })
        })
        column.translate(with: .cloud(.anthropic), for: clip, isImage: false, itemText: "Quarterly plan")
        await waitUntil("the column asks") {
            if case .asking? = column.translationColumn { return true }
            return false
        }

        column.answerQuestion(send: false)

        // Nothing was sent: the column offers to translate with the model chosen for the item.
        XCTAssertNil(cloud.text.request(0))
        XCTAssertEqual(column.engine, .cloud("Claude Haiku 5.5"))
    }

    func testTheWithMenusOfferTheEnginesForAnItemAndNameWhereItsRequestsGo() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let other = try await insertClip("Quarterly plan", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    consent: try await consent(answered: [.image]))
        let here = RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false)
        let reader = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true,
                                         readsImages: true)
        let translator = RequestEngineOption(choice: .cloud(.openAI), title: "GPT-6 Luna", isDefault: true)
        var cloud = false
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, requestEngine: { _ in .success(nil) },
                                         providerEngine: { _, _ in .success(SendingImageTranslator()) })
            services.engineChoices = { operation in
                guard cloud else { return [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)] }
                return operation == .extractText ? [here, reader] : [here, translator]
            }
            return services
        })
        // With nothing but this Mac to choose, there is no choice to make, and nothing is named.
        let alone = try XCTUnwrap(column.engines(for: .extractText, of: image, isImage: true, hasKeptText: false))
        XCTAssertEqual(alone.options.map(\.choice), [.onThisMac])
        XCTAssertEqual(alone.destination, RequestDestination())

        // The engines Settings chose are checked, and named where a request goes.
        cloud = true
        let text = try XCTUnwrap(column.engines(for: .extractText, of: image, isImage: true, hasKeptText: false))
        XCTAssertEqual(text.options, [here, reader])
        XCTAssertEqual(text.current, .cloud(.anthropic))
        XCTAssertEqual(text.destination, RequestDestination(models: ["Claude Haiku 5.5"]))
        // An image whose text isn't known goes first to the model that reads it, then to the one that translates.
        XCTAssertEqual(column.engines(for: .translate, of: image, isImage: true, hasKeptText: false)?.destination,
                       RequestDestination(models: ["Claude Haiku 5.5", "GPT-6 Luna"]))
        // An image whose text was kept from before, a text, and nothing selected go only to the translator.
        XCTAssertEqual(column.engines(for: .translate, of: image, isImage: true, hasKeptText: true)?.destination,
                       RequestDestination(models: ["GPT-6 Luna"]))
        XCTAssertEqual(column.engines(for: .translate, of: other, isImage: false, hasKeptText: false)?.destination,
                       RequestDestination(models: ["GPT-6 Luna"]))
        let nothing = try XCTUnwrap(column.engines(for: .translate, of: nil, isImage: false, hasKeptText: false))
        XCTAssertEqual(nothing.current, .cloud(.openAI))
        XCTAssertEqual(nothing.destination, RequestDestination(models: ["GPT-6 Luna"]))
        // Once its text is being read, the image goes only to the translator.
        column.showText(image)
        _ = try await startedSource(recognizer, 0)
        XCTAssertEqual(column.engines(for: .translate, of: image, isImage: true, hasKeptText: false)?.destination,
                       RequestDestination(models: ["GPT-6 Luna"]))

        // Chosen for the item, this Mac is checked for it and names nothing; another item goes where Settings says.
        column.extractText(with: .onThisMac, for: image)
        let chosen = try XCTUnwrap(column.engines(for: .extractText, of: image, isImage: true, hasKeptText: false))
        XCTAssertEqual(chosen.current, .onThisMac)
        XCTAssertEqual(chosen.destination, RequestDestination())
        XCTAssertEqual(column.engines(for: .extractText, of: other, isImage: true, hasKeptText: false)?.current,
                       .cloud(.anthropic))
    }

    func testTheColumnsSubtitleChoosesTheEngineForWhatItShows() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let image = try await insertClip("Screenshot", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    consent: try await consent(answered: [.text, .image]))
        let cloud = SendingImageTranslator()
        var offered: Set<DerivedTextOperation> = []
        let here = RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)
        let haiku = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, requestEngine: { _ in .success(nil) },
                                         providerEngine: { _, _ in .success(cloud) })
            services.engineChoices = { offered.contains($0) ? [here, haiku] : [here] }
            services.offersEngineChoice = { offered.contains($0) }
            return services
        })
        // With nothing shown, or nothing but this Mac to choose, the subtitle is no menu.
        XCTAssertFalse(column.choosesEngine)
        XCTAssertNil(column.engineMenu())
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        _ = try await startedTranslation(translator, 0)
        XCTAssertFalse(column.choosesEngine)
        XCTAssertNil(column.engineMenu())
        // Each column asks by its own task: engines to choose for the text in images make no translation's menu.
        offered = [.extractText]
        XCTAssertFalse(column.choosesEngine)
        XCTAssertNil(column.engineMenu())
        offered = [.translate]
        XCTAssertTrue(column.choosesEngine)
        let menu = try XCTUnwrap(column.engineMenu())
        XCTAssertEqual(menu.options, [here, haiku])
        XCTAssertEqual(menu.current, .onThisMac)

        // Chosen there, the item is translated again with it, which is checked for the item from then on.
        column.chooseEngine(.cloud(.anthropic))
        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertEqual(column.engineMenu()?.current, .cloud(.anthropic))
        // The text beside an image asks for its own task, and is made again with the engine chosen there.
        column.showText(image)
        XCTAssertFalse(column.choosesEngine)
        offered = [.extractText]
        XCTAssertTrue(column.choosesEngine)
        column.chooseEngine(.cloud(.anthropic))
        _ = try await startedSource(cloud.recognizer, 0)
        XCTAssertEqual(column.engineMenu()?.current, .cloud(.anthropic))
    }

    func testWithoutTheCheapCheckTheSubtitleCountsTheEngines() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        var choices = [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)]
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator)
            services.engineChoices = { _ in choices }
            return services
        })
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        _ = try await startedTranslation(translator, 0)
        XCTAssertFalse(column.choosesEngine)

        choices.append(RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false))

        XCTAssertTrue(column.choosesEngine)
    }

    func testTheSubtitlesMenuTellsTheItemAndTheResultItChoosesForApart() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Quarterly plan", into: controller)
        let other = try await insertClip("Weekly notes", into: controller)
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    translator: ScriptedTranslator(),
                                                    consent: try await consent(answered: [.text, .image]))
        let cloud = SendingImageTranslator()
        let here = RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)
        let haiku = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, requestEngine: { _ in .success(nil) },
                                         providerEngine: { _, _ in .success(cloud) })
            services.engineChoices = { _ in [here, haiku] }
            services.offersEngineChoice = { _ in true }
            return services
        })

        // The same item, but its other result: chosen for the image's translation, nothing is made of its text.
        column.showTranslation(image, isImage: true, itemText: nil)
        let forTranslation = try XCTUnwrap(column.engineChooser())
        column.showText(image)
        forTranslation.choose(.cloud(.anthropic))
        XCTAssertEqual(column.engineMenu()?.current, .onThisMac)
        // The same result, but another item: chosen for one text's translation, nothing is chosen for another's.
        column.showTranslation(note, isImage: false, itemText: "Quarterly plan")
        let forNote = try XCTUnwrap(column.engineChooser())
        column.showTranslation(other, isImage: false, itemText: "Weekly notes")
        forNote.choose(.cloud(.anthropic))
        XCTAssertEqual(column.engineMenu()?.current, .onThisMac)
        // The same item saved again after an edit is still the item it was chosen for.
        column.showTranslation(note, isImage: false, itemText: "Quarterly plan")
        let forEdited = try XCTUnwrap(column.engineChooser())
        let edited = ContentRef(itemID: note.itemID, facet: note.facet, version: ContentVersion(),
                                digest: Data(repeating: 9, count: 32))
        column.follow(edited, itemText: "Quarterly plan, edited.")
        XCTAssertEqual(column.engineMenu()?.current, .onThisMac, "Nothing chosen for it yet")
        forEdited.choose(.cloud(.anthropic))
        XCTAssertEqual(column.engineMenu()?.current, .cloud(.anthropic))
        _ = try await startedTranslation(cloud.text, 0)
        // The choices made for what the column no longer showed sent nothing: the edited text's is the only request.
        XCTAssertNil(cloud.recognizer.source(0))
        XCTAssertNil(cloud.text.request(1))
    }

    func testTheSubtitlesMenuChoosesOnlyForWhatTheColumnShowedAsItOpened() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator,
                                                    consent: try await consent(answered: [.text, .image]))
        let cloud = SendingImageTranslator()
        let here = RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)
        let haiku = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, requestEngine: { _ in .success(nil) },
                                         providerEngine: { _, _ in .success(cloud) })
            services.engineChoices = { _ in [here, haiku] }
            services.offersEngineChoice = { _ in true }
            return services
        })
        XCTAssertNil(column.engineChooser(), "Nothing shown")
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        let translating = try await startedTranslation(translator, 0)
        let chooser = try XCTUnwrap(column.engineChooser())
        XCTAssertEqual(chooser.title, "Translate With")
        XCTAssertEqual(chooser.engines.current, .onThisMac)

        // While the menu is open, the column moves on to an image's text: the choice makes nothing of it.
        translating.send(.started(GenerationInfo(engine: "On this Mac")), .delta("Plan"), .finished(.completed))
        column.showText(image)
        _ = try await startedSource(recognizer, 0)
        XCTAssertEqual(column.engineChooser()?.title, "Extract Text With")
        chooser.choose(.cloud(.anthropic))
        XCTAssertNil(cloud.recognizer.source(0), "The image isn't sent")
        XCTAssertNil(cloud.text.request(0), "Nor is the text")
        XCTAssertEqual(column.engineMenu()?.current, .onThisMac, "Nothing was chosen for the image")
        // The image's own menu chooses for it.
        try XCTUnwrap(column.engineChooser()).choose(.cloud(.anthropic))
        _ = try await startedSource(cloud.recognizer, 0)
    }

    func testTheColumnsSubtitleIsTheMenuOfEnginesWhereThereIsAChoice() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let note = try await insertClip("Quarterly plan", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator)
            services.offersEngineChoice = { _ in true }
            return services
        })
        var opened: [(view: NSView, point: NSPoint)] = []
        let (hosting, window, status) = AccessibilityTree.host(
            LibraryResultColumnView(resultColumn: column, returnFocusToList: {}, openLanguageMenu: { _, _ in },
                                    openEngineMenu: { opened.append(($0, $1)) }),
            size: NSSize(width: 480, height: 400))
        defer { window.close() }
        func element(_ identifier: String) -> NSObject? {
            AccessibilityTree.identified(identifier, in: AccessibilityTree.elements(in: hosting))
        }

        column.showText(image)
        let reading = try await startedSource(recognizer, 0)

        let built = AccessibilityTree.waitUntil { element("LibraryTextInImage") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        XCTAssertTrue(AccessibilityTree.waitUntil { element("LibraryTextInImageEngine") != nil },
                      "The text's subtitle is the menu of engines")
        // The subtitle is a button that opens the menu of engines at its lower left, as a pop-up menu does.
        let menu = try XCTUnwrap(element("LibraryTextInImageEngine"))
        XCTAssertEqual(AccessibilityTree.role(of: menu), .button)
        AccessibilityTree.press(menu)
        XCTAssertEqual(opened.count, 1)
        let first = try XCTUnwrap(opened.first)
        let frame = try XCTUnwrap((menu as? any NSAccessibilityElementProtocol)?.accessibilityFrame())
        let onScreen = window.convertPoint(toScreen: first.view.convert(first.point, to: nil))
        XCTAssertEqual(onScreen.x, frame.minX, accuracy: 2)
        XCTAssertEqual(onScreen.y, frame.minY - 4, accuracy: 2, "4 points below the subtitle")
        // So is a translation's, once this Mac is free to make it.
        reading.send(.started(GenerationInfo(engine: "On this Mac")), .delta("Quarterly plan"), .finished(.completed))
        column.showTranslation(note, isImage: false, itemText: "Quarterly plan")
        _ = try await startedTranslation(translator, 0)
        XCTAssertTrue(AccessibilityTree.waitUntil { element("LibraryTranslationEngine") != nil })
        AccessibilityTree.press(try XCTUnwrap(element("LibraryTranslationEngine")))
        XCTAssertEqual(opened.count, 2)
    }

    func testTheColumnsSubtitleIsOnlyWordsWhereOnlyThisMacMakesIt() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator)
            services.offersEngineChoice = { _ in false }
            return services
        })
        let (hosting, window, status) = AccessibilityTree.host(
            LibraryResultColumnView(resultColumn: column, returnFocusToList: {}, openLanguageMenu: { _, _ in },
                                    openEngineMenu: { _, _ in }),
            size: NSSize(width: 480, height: 400))
        defer { window.close() }
        column.showText(image)
        _ = try await startedSource(recognizer, 0)
        let words = TextColumnWords.subtitle(for: try XCTUnwrap(column.textColumn), engine: column.engine,
                                             usage: column.usage)
        let built = AccessibilityTree.waitUntil {
            AccessibilityTree.identified("LibraryTextInImage", in: AccessibilityTree.elements(in: hosting)) != nil
        }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        XCTAssertTrue(AccessibilityTree.waitUntil {
            AccessibilityTree.elements(in: hosting).contains(where: AccessibilityTree.reads(words))
        }, words)
        XCTAssertTrue(try XCTUnwrap(column.textColumn).namesItsEngine, "The subtitle names its engine here")

        XCTAssertNil(AccessibilityTree.identified("LibraryTextInImageEngine", in: AccessibilityTree.elements(in: hosting)))
    }

    func testAnImageTranslatedOnThisMacForTheItemNamesNoModelThatReadsIt() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: try await consent(answered: [.image]))
        let reader = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true,
                                         readsImages: true)
        let here = RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, requestEngine: { _ in .success(nil) },
                                         providerEngine: { _, _ in .success(SendingImageTranslator()) })
            services.engineChoices = { _ in [here, reader] }
            return services
        })
        XCTAssertEqual(column.engines(for: .translate, of: image, isImage: true, hasKeptText: false)?.destination,
                       RequestDestination(models: ["Claude Haiku 5.5"]),
                       "Read and translated in one request by Settings' model, which reads images")

        // Chosen to be translated on this Mac, the image is read here too, before its text is: nothing is named.
        column.translate(with: .onThisMac, for: image, isImage: true, itemText: nil)

        let engines = try XCTUnwrap(column.engines(for: .translate, of: image, isImage: true, hasKeptText: false))
        XCTAssertEqual(engines.current, .onThisMac)
        XCTAssertEqual(engines.destination, RequestDestination())
    }

    func testAProviderChosenForTheItemThatIsOfferedNoMoreSaysWhyItCantGo() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: try await consent(answered: [.text]))
        var offered = true
        let anthropic = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, requestEngine: { _ in .success(nil) },
                                         providerEngine: { _, provider in
                offered ? .success(SendingImageTranslator()) : .failure(ProviderConnections.noKey(for: provider))
            })
            services.engineChoices = { _ in
                [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)] + (offered ? [anthropic] : [])
            }
            return services
        })
        column.translate(with: .cloud(.anthropic), for: clip, isImage: false, itemText: "Quarterly plan")

        // Its key gone, the provider is named by itself, saying why, though only this Mac is offered now.
        offered = false
        let engines = try XCTUnwrap(column.engines(for: .translate, of: clip, isImage: false, hasKeptText: false))
        XCTAssertEqual(engines.options.map(\.choice), [.onThisMac])
        XCTAssertEqual(engines.current, .cloud(.anthropic))
        XCTAssertEqual(engines.destination,
                       RequestDestination(models: ["Anthropic"],
                                          unavailable: ProviderConnections.noKey(for: .anthropic).message))
    }

    func testTheWithMenusReadWhetherAnEntryIsAnImageAndItsTextWasKept() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let note = try await insertClip("Quarterly plan", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: try await consent(answered: [.image]))
        let reader = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true,
                                         readsImages: true)
        let translator = RequestEngineOption(choice: .cloud(.openAI), title: "GPT-6 Luna", isDefault: true)
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, requestEngine: { _ in .success(nil) },
                                         providerEngine: { _, _ in .success(SendingImageTranslator()) })
            services.engineChoices = { $0 == .extractText ? [reader] : [translator] }
            return services
        })
        let marks = LibraryResultMarks(derivedText: { coordinator })
        let imageRow = LibraryEntry(id: image.itemID, ref: image, title: "Synthetic", snippet: nil,
                                    lastCopiedAt: Date(), kind: .image, isMemo: false)
        let noteRow = LibraryEntry(id: note.itemID, ref: note, title: "Synthetic", snippet: nil, lastCopiedAt: Date(),
                                   kind: .text, isMemo: false)

        // An image is read first; a text isn't.
        XCTAssertEqual(column.engines(for: .translate, of: imageRow, marks: marks)?.destination,
                       RequestDestination(models: ["Claude Haiku 5.5", "GPT-6 Luna"]))
        XCTAssertEqual(column.engines(for: .translate, of: noteRow, marks: marks)?.destination,
                       RequestDestination(models: ["GPT-6 Luna"]))
        // Once the rows know its text was kept, the image isn't read first either.
        try await keep("Kept plan", of: image, in: store)
        marks.read(for: [imageRow, noteRow])
        await waitUntil("the rows know the kept text") { marks.hasKeptText(image) }
        XCTAssertEqual(column.engines(for: .translate, of: imageRow, marks: marks)?.destination,
                       RequestDestination(models: ["GPT-6 Luna"]))
    }

    func testARequestThatCantGoSaysWhyRatherThanBeingMadeOnThisMac() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    consent: try await consent(answered: [.text]))
        let noKey = ProviderConnections.noKey(for: .openAI)
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .failure(noKey) })
        })

        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")

        await waitUntil("the column says why") {
            if case .failed(let error, _)? = column.translationColumn { return error == noKey }
            return false
        }
        XCTAssertNil(translator.request(0), "Nothing is translated on this Mac instead")
    }

    func testTheColumnsQuestionIsWhatTheItemMenuAnswers() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: try await consent(answered: []))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(cloud) })
        })
        XCTAssertNil(column.menuQuestion)

        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")

        await waitUntil("the column asks") { column.menuQuestion != nil }
        XCTAssertEqual(column.menuQuestion, ActionMenu.Question(provider: .anthropic, content: .text,
                                                                 offersDontAskAgain: true, keepsAnswer: true))
        column.setKeepsAnswer(false)
        XCTAssertEqual(column.menuQuestion?.keepsAnswer, false)
        column.answerQuestion(send: false)
        XCTAssertNil(column.menuQuestion)
        // The text in an image is asked about as the image it sends.
        column.showText(image)
        await waitUntil("the text column asks") { column.menuQuestion != nil }
        XCTAssertEqual(column.menuQuestion?.content, .image)
    }

    func testAQuestionAskedEveryTimeOffersNoDontAskAgainToTheItemMenu() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: try await consent(answered: [], asksEveryTime: true))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(cloud) })
        })

        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")

        await waitUntil("the column asks") { column.menuQuestion != nil }
        XCTAssertEqual(column.menuQuestion?.offersDontAskAgain, false)
    }

    func testUseOnThisMacHoldsForTheItemUntilTheDetailShowsAnother() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let other = try await insertClip("Second synthetic note", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    consent: try await consent(answered: [.text]))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { .success($0 == .translate ? cloud : nil) })
        })
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        try await startedTranslation(cloud.text, 0).end(throwing: region)
        await waitUntil("the translation failed") { column.translationColumn?.isFailed == true }

        column.useOnThisMac()

        // Made on this Mac, and so is another language for the same item.
        _ = try await startedTranslation(translator, 0)
        column.translate(into: Locale.Language(identifier: "de"))
        _ = try await startedTranslation(translator, 1)
        XCTAssertNil(cloud.text.request(1))
        // Another item still goes where Settings chose.
        column.showTranslation(other, isImage: false, itemText: "Second synthetic note")
        _ = try await startedTranslation(cloud.text, 1)
        // Once the detail shows another item, Settings chooses again for the first.
        column.follow(other)
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        column.translate(into: Locale.Language(identifier: "fr"))
        _ = try await startedTranslation(cloud.text, 2)
        XCTAssertNil(translator.request(2))
    }

    func testAnEngineChosenForTheItemMakesItAgainThereAndTryAgainGoesThereToo() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    consent: try await consent(answered: [.text]))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(nil) }, providerEngine: { _, provider in
                provider == .anthropic ? .success(cloud) : .failure(ProviderConnections.noKey(for: provider))
            })
        })

        column.translate(with: .cloud(.anthropic), for: clip, isImage: false, itemText: "Quarterly plan")

        XCTAssertEqual(column.showing, .translation)
        try await startedTranslation(cloud.text, 0).end(throwing: overloaded)
        await waitUntil("the translation failed") { column.translationColumn?.isFailed == true }
        // Trying again goes there too, whatever Settings chooses.
        column.translate()
        _ = try await startedTranslation(cloud.text, 1)
        XCTAssertNil(translator.request(0))
    }

    func testTheItemsTextIsMadeAgainWhereItWasChosenToBe() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    consent: try await consent(answered: [.image]))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(nil) },
                          providerEngine: { _, _ in .success(cloud) })
        })

        column.extractText(with: .cloud(.anthropic), for: image)

        XCTAssertEqual(column.showing, .text)
        try await startedSource(cloud.recognizer, 0).end(throwing: overloaded)
        await waitUntil("the recognition failed") { column.textColumn?.offersTryAgain == true }
        column.extractText()
        _ = try await startedSource(cloud.recognizer, 1)
        XCTAssertNil(recognizer.source(0), "Nothing is recognized on this Mac")
        // Use on This Mac makes it here.
        column.useOnThisMac()
        _ = try await startedSource(recognizer, 0)
    }

    func testTranslatingAnImageOnThisMacReadsItHereWhereverItsTextWasChosenToBeMade() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    consent: try await consent(answered: [.image]))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(nil) },
                          providerEngine: { _, _ in .success(cloud) })
        })
        column.extractText(with: .cloud(.anthropic), for: image)
        try await startedSource(cloud.recognizer, 0).end(throwing: overloaded)
        await waitUntil("the recognition failed") { column.textColumn?.offersTryAgain == true }

        column.translate(with: .onThisMac, for: image, isImage: true, itemText: nil)

        _ = try await startedSource(recognizer, 0)
        XCTAssertNil(cloud.recognizer.source(1), "The image stays on this Mac")
    }

    func testTheLibrarysOwnImageRequestsGoToTheEnginesSettingsChose() async throws {
        let (controller, store) = try await makeStore()
        let first = try await insertClip("Screenshot", into: controller)
        let second = try await insertClip("Second screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    consent: try await consent(answered: [.image]))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { .success($0 == .extractText ? cloud : nil) })
        })

        column.showText(first)
        _ = try await startedSource(cloud.recognizer, 0)
        // An image translated on this Mac is read where Settings reads images.
        column.showTranslation(second, isImage: true, itemText: nil)
        _ = try await startedSource(cloud.recognizer, 1)

        XCTAssertNil(recognizer.source(0), "Nothing is recognized on this Mac")
    }

    func testAnImagesTextIsReadForItsTranslationWhereItsTextWasChosenToBeMade() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    consent: try await consent(answered: [.image, .text]))
        let reader = SendingImageTranslator()
        let translator = SendingImageTranslator(readsImages: false, model: CatalogModel(
            provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna", outputLimit: 8_192))
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(nil) }, providerEngine: { _, provider in
                .success(provider == .anthropic ? reader : translator)
            })
        })
        column.extractText(with: .cloud(.anthropic), for: image)
        try await startedSource(reader.recognizer, 0).end(throwing: overloaded)
        await waitUntil("the recognition failed") { column.textColumn?.offersTryAgain == true }

        // Translated by another model, the text is read first where it was chosen to be made.
        column.translate(with: .cloud(.openAI), for: image, isImage: true, itemText: nil)

        _ = try await startedSource(reader.recognizer, 1)
        XCTAssertNil(recognizer.source(0), "Nothing is recognized on this Mac")
    }

    func testAFailureThatLeftTextKeptFromBeforeIsTriedAgainWhenAskedAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        try await keep("Kept plan", of: image, in: store)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        await waitUntil("the kept text shows") { column.text == "Kept plan" }
        column.extractText()
        try await started(recognizer, 0).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                       message: "Synthetic failure."))
        await waitUntil("it failed beside the kept text") { saysFailed(column.textColumn) }

        // Something was kept, so only asking again makes it try again.
        column.showText(image)

        _ = try await started(recognizer, 1)
    }

    func testAnImageKeptAsHavingNoTextSaysSoAndIsTriedAgainWhenAskedAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Blank", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        try await keep("", of: image, in: store)
        let column = LibraryResultColumn(services: { self.services(coordinator) })

        column.showText(image)

        await waitUntil("what was found shows") { column.textColumn == .noText }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [], "Not read again")
        XCTAssertNil(column.text, "Nothing to copy or save")
        // Asked again, it tries again.
        column.showText(image)
        _ = try await started(recognizer, 0)
    }

    func testTextKeptFromBeforeShowsWithoutRecognizingAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        try await keep("Kept plan", of: image, in: store)
        let column = LibraryResultColumn(services: { self.services(coordinator) })

        column.showText(image)

        await waitUntil("the kept text shows") {
            column.textColumn == .text("Kept plan", keepsLineBreaks: true, status: .complete)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [])
    }

    func testShowingTheColumnAgainAfterAFailureTriesAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        try await started(recognizer, 0).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                       message: "Synthetic failure."))
        await waitUntil("it failed") { saysFailed(column.textColumn) }

        column.showText(image)

        try await started(recognizer, 1).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                       message: "Synthetic failure."))
        await waitUntil("it failed again") { saysFailed(column.textColumn) }
        // Try Again in the column does the same.
        column.extractText()
        _ = try await started(recognizer, 2)
    }

    func testShowingTheTextAgainWaitsAsLongAsTheProviderAsked() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.extractText, now: { clock.now })
        let (column, image) = (cloud.column, cloud.item)
        column.showText(image)
        try await startedSource(cloud.engine.recognizer, 0).end(throwing: tooManyRequests(waiting: 20))
        await waitUntil("it failed") { saysFailed(column.textColumn) }
        XCTAssertEqual(column.tooSoonToTryAgain(.extractText, for: image), .seconds(20))

        clock.now += 5
        column.showText(image)

        XCTAssertEqual(cloud.recorder.said.last, "Try again in 15 seconds", "Nothing is sent before then")
        XCTAssertFalse(cloud.coordinator.isWaitingToStart(image, operation: .extractText))
        XCTAssertTrue(saysFailed(column.textColumn))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.engine.recognizer.source(1))
        // Closed, as the detail moves on, and opened again, the column shows why and how long is left, and sends
        // nothing.
        column.close()
        column.showText(image)
        await waitUntil("it shows the failure") { saysFailed(column.textColumn) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.engine.recognizer.source(1))
        clock.now += 15
        column.showText(image)
        _ = try await startedSource(cloud.engine.recognizer, 1)
    }

    func testExtractTextWithTheModelThatWasTurnedAwayWaitsAndThisMacGoes() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.extractText, now: { clock.now })
        let (column, image) = (cloud.column, cloud.item)
        column.showText(image)
        try await startedSource(cloud.engine.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("it failed") { saysFailed(column.textColumn) }
        column.close()
        cloud.recorder.said = []

        // Extract Text With the model that turned it away asks for the same request: the column opens on why, and
        // says how long is left with its name, once.
        column.extractText(with: .cloud(.anthropic), for: image)

        XCTAssertEqual(column.showing, .text, "The column shows why")
        XCTAssertFalse(cloud.coordinator.isWaitingToStart(image, operation: .extractText))
        await waitUntil("the column says how long is left") {
            cloud.recorder.said.contains("Text in Image, with Claude Haiku 5.5. Try again in 10 minutes")
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cloud.recorder.said.filter { $0.contains("Try again in") }.count, 1, "\(cloud.recorder.said)")
        XCTAssertNil(cloud.engine.recognizer.source(1))
        // This Mac is another engine, which goes, and says no wait. What it ends with doesn't end the model's wait.
        cloud.recorder.said = []
        column.extractText(with: .onThisMac, for: image)
        XCTAssertFalse(cloud.recorder.said.contains { $0.contains("Try again in") }, "\(cloud.recorder.said)")
        try await started(cloud.recognizer, 0).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                             message: "Synthetic failure."))
        await waitUntil("this Mac failed") {
            if case .failed(let error)? = column.textColumn { error.message == "Synthetic failure." } else { false }
        }
        cloud.recorder.said = []
        column.extractText(with: .cloud(.anthropic), for: image)
        XCTAssertEqual(cloud.recorder.said.last, "Try again in 10 minutes")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.engine.recognizer.source(1))
        clock.now += 600
        column.extractText(with: .cloud(.anthropic), for: image)
        _ = try await startedSource(cloud.engine.recognizer, 1)
    }

    func testAModelChosenWaitsAfterTheDetailMovesOnAndThisMacGoes() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.extractText, settingsChoosesCloud: false, now: { clock.now })
        let (column, image) = (cloud.column, cloud.item)
        column.extractText(with: .cloud(.anthropic), for: image)
        try await startedSource(cloud.engine.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("it failed") { saysFailed(column.textColumn) }
        // As the detail moves on, the column closes and what was chosen for the item goes: Settings reads on this Mac.
        column.follow(nil)
        cloud.recorder.said = []

        // Extract Text With the model that turned it away waits, and the column opens on why, saying with its name how
        // long is left, once.
        column.extractText(with: .cloud(.anthropic), for: image)

        await waitUntil("it shows the failure") { saysFailed(column.textColumn) }
        await waitUntil("the column says how long is left") {
            cloud.recorder.said.contains { $0.hasSuffix(". Try again in 10 minutes") }
        }
        XCTAssertEqual(cloud.recorder.said.filter { $0.contains("Try again in") }.count, 1, "\(cloud.recorder.said)")
        // Chosen for the item, the model is what Try Again asks for now: the column counts down beside it.
        guard case .failed(let shown)? = column.textColumn else { return XCTFail("The failure shows") }
        XCTAssertEqual(shown.notBefore, Date(timeIntervalSinceReferenceDate: 800_000_600))
        XCTAssertEqual(column.tooSoonToTryAgain(.extractText, for: image), .seconds(600))
        // This Mac, chosen with With, goes at once.
        column.extractText(with: .onThisMac, for: image)
        _ = try await started(cloud.recognizer, 0)
        XCTAssertNil(cloud.engine.recognizer.source(1))
    }

    func testTheColumnsOwnTryAgainBesideNoTextWaitsAndSaysWhy() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.extractText, now: { clock.now })
        let (column, image) = (cloud.column, cloud.item)
        column.showText(image)
        try await startedSource(cloud.engine.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("it failed") { saysFailed(column.textColumn) }
        column.extractText(with: .onThisMac, for: image)
        try await started(cloud.recognizer, 0).send(.started(info), .finished(.completed))
        await waitUntil("this Mac found no text") { column.textColumn == .noText }
        // As the detail moves on and comes back, its requests go where Settings sends them: to the model.
        column.follow(nil)
        column.showText(image)
        await waitUntil("it shows no text") { column.textColumn == .noText }
        cloud.recorder.said = []

        // The column's own Try Again: a beep, how long is left, and the column says why; nothing is sent.
        column.extractTextAgain()

        XCTAssertTrue(cloud.recorder.said.contains("Try again in 10 minutes"), "\(cloud.recorder.said)")
        guard case .failedAgain(.noText, let failure)? = column.textColumn else {
            return XCTFail("Beside no text, it says why: \(String(describing: column.textColumn))")
        }
        XCTAssertEqual(failure.notBefore, Date(timeIntervalSinceReferenceDate: 800_000_600))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.engine.recognizer.source(1))
    }

    func testBesideTextMadeTryAgainThatGoesToThisMacDoesntCountDown() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.extractText, settingsChoosesCloud: false, now: { clock.now })
        let (column, image) = (cloud.column, cloud.item)
        column.showText(image)
        try await started(cloud.recognizer, 0).send(.started(info), .delta("Open daily"), .finished(.completed))
        await waitUntil("this Mac read it") { if case .text? = column.textColumn { true } else { false } }
        column.extractText(with: .cloud(.anthropic), for: image)
        try await startedSource(cloud.engine.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the model failed beside it") {
            if case .failedAgain? = column.textColumn { true } else { false }
        }
        guard case .failedAgain(_, let chosen)? = column.textColumn else { return XCTFail("It failed beside it") }
        XCTAssertEqual(chosen.notBefore, Date(timeIntervalSinceReferenceDate: 800_000_600),
                       "Try Again goes to the model chosen, which waits")

        // As the detail moves on and comes back, Try Again goes to this Mac, as Settings says: nothing counts down.
        column.follow(nil)
        column.showText(image)

        await waitUntil("the failure shows beside the text") {
            if case .failedAgain? = column.textColumn { true } else { false }
        }
        guard case .failedAgain(_, let shown)? = column.textColumn else { return XCTFail("It failed beside it") }
        XCTAssertNil(shown.notBefore)
        XCTAssertNil(cloud.recognizer.source(1), "Nothing is read again")
    }

    func testAHeldRequestOpeningTheColumnOnWorkUnderWaySaysItsWait() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.extractText, now: { clock.now })
        let (column, image) = (cloud.column, cloud.item)
        column.showText(image)
        try await startedSource(cloud.engine.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("it failed") { saysFailed(column.textColumn) }
        // This Mac reads it meanwhile, and the column closes on its way.
        column.extractText(with: .onThisMac, for: image)
        _ = try await started(cloud.recognizer, 0)
        column.close()
        cloud.recorder.said = []

        // Extract Text With the model that waits: nothing is sent, this Mac's reading goes on, and the column opening
        // on it says, with its name, how long is left of the model's wait.
        column.extractText(with: .cloud(.anthropic), for: image)

        await waitUntil("the column says how long is left") {
            cloud.recorder.said.contains { $0.hasSuffix(". Try again in 10 minutes") }
        }
        XCTAssertNil(cloud.engine.recognizer.source(1))
    }

    func testTheAccountPageThatSetsAFailureRightOpensInABrowser() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) })
        let page = AccountPage(provider: .openAI, kind: .spendingLimits)

        column.openAccountPage(page)

        XCTAssertEqual(recorder.openedPages, [URL(string: "https://platform.openai.com/settings/organization/limits")!])
    }

    func testAnotherLanguageOpeningTheColumnGoesAndSaysNoWait() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.translate, now: { clock.now })
        let (column, clip) = (cloud.column, cloud.item)
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        try await startedTranslation(cloud.engine.text, 0).end(throwing: tooManyRequests(waiting: 90))
        await waitUntil("it failed") { column.translationColumn?.isFailed == true }
        let failed = try XCTUnwrap(column.translationColumn?.askedLanguage)
        column.close()
        cloud.recorder.said = []

        // Chosen from the language menu, another language is a new request, which goes: the column opening on it says
        // its name, not the wait of the language that failed.
        column.chooseLanguage(failed.hasPrefix("fr") ? "de" : "fr", for: clip, isImage: false,
                              itemText: "Quarterly plan")

        _ = try await startedTranslation(cloud.engine.text, 1)
        await waitUntil("the column is said") { !cloud.recorder.said.isEmpty }
        XCTAssertFalse(cloud.recorder.said.contains { $0.contains("Try again in") }, "\(cloud.recorder.said)")
    }

    func testShowingTheTranslationAgainWaitsAsLongAsTheProviderAsked() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = try await makeCloudColumn(.translate, now: { clock.now })
        let (column, clip) = (cloud.column, cloud.item)
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        try await startedTranslation(cloud.engine.text, 0).end(throwing: tooManyRequests(waiting: 90))
        await waitUntil("it failed") { column.translationColumn?.isFailed == true }
        XCTAssertEqual(column.tooSoonToTranslate(clip, isImage: false, into: nil), .seconds(90))
        guard case .failed(let shown, _)? = column.translationColumn else { return XCTFail("It failed") }
        XCTAssertEqual(shown.notBefore, Date(timeIntervalSinceReferenceDate: 800_000_090), "It counts down")

        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")

        XCTAssertEqual(cloud.recorder.said.last, "Try again in 1 minute, 30 seconds", "Nothing is sent before then")
        XCTAssertEqual(column.translationColumn?.isFailed, true)
        // So do Translate With the model that turned it away, and the language that failed, from the language menu.
        cloud.recorder.said = []
        column.translate(with: .cloud(.anthropic), for: clip, isImage: false, itemText: "Quarterly plan")
        XCTAssertTrue(cloud.recorder.said.contains("Try again in 1 minute, 30 seconds"), "\(cloud.recorder.said)")
        let failed = try XCTUnwrap(column.translationColumn?.askedLanguage)
        cloud.recorder.said = []
        column.chooseLanguage(failed)
        await waitUntil("the language menu's choice waits") {
            cloud.recorder.said.contains("Try again in 1 minute, 30 seconds")
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.engine.text.request(1))
        // Closed, the column opens on the wait for either, and says how long is left with its name, once.
        for ask in [{ column.translate(with: .cloud(.anthropic), for: clip, isImage: false, itemText: "Quarterly plan") },
                    { column.chooseLanguage(failed, for: clip, isImage: false, itemText: "Quarterly plan") }] {
            column.close()
            cloud.recorder.said = []
            ask()
            await waitUntil("the column says how long is left") {
                cloud.recorder.said.contains { $0.hasSuffix(". Try again in 1 minute, 30 seconds") }
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(cloud.recorder.said.filter { $0.contains("Try again in") }.count, 1,
                           "\(cloud.recorder.said)")
        }
        XCTAssertNil(cloud.engine.text.request(1))
        // Another language, or this Mac, is a new request, which goes.
        let other = Locale.Language(identifier: failed.hasPrefix("fr") ? "de" : "fr")
        XCTAssertNil(column.tooSoonToTranslate(clip, isImage: false, into: other))
        XCTAssertNil(column.tooSoon(.translate, for: clip, choosing: .onThisMac, isImage: false))
        clock.now += 90
        column.showTranslation(clip, isImage: false, itemText: "Quarterly plan")
        _ = try await startedTranslation(cloud.engine.text, 1)
    }

    func testTheColumnClosesAsTheDetailMovesOnAndTheRecognitionGoesOn() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let other = try await insertClip("Diagram", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        let engine = try await started(recognizer, 0)

        // The detail goes on showing the image: the column stays.
        column.follow(image)
        XCTAssertEqual(column.ref, image)
        column.follow(other)

        XCTAssertNil(column.ref)
        XCTAssertNil(column.textColumn)
        XCTAssertNotNil(coordinator.job(for: image, operation: .extractText), "What the person asked for goes on")
        // Coming back doesn't open the column again by itself.
        column.follow(image)
        XCTAssertNil(column.ref)
        engine.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the text is kept") { self.hasSettled(coordinator, image) }
        let kept = try await store.result(for: image, operation: .extractText)
        XCTAssertEqual(kept?.text, "Quarterly plan")
    }

    func testClosingTheColumnForgetsWhatItSaid() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        try await keep("Kept plan", of: image, in: store)
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) })
        column.showText(image)
        await waitUntil("the kept text shows") { column.text == "Kept plan" }
        _ = await column.saveAsSnippet()
        XCTAssertNotNil(column.saveMessage)

        column.close()

        XCTAssertNil(column.ref)
        XCTAssertNil(column.textColumn)
        XCTAssertNil(column.saveMessage)
        // Opened again, saving the text makes it a snippet again.
        column.showText(image)
        await waitUntil("the kept text shows again") { column.text == "Kept plan" }
        let again = await column.saveAsSnippet()
        XCTAssertEqual(again, "Text saved to Snippets")
    }

    func testTheLinePointedAtIsForgottenAsTheColumnClosesOrOpensAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        try await keep("Kept plan", of: image, in: store)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        await waitUntil("the kept text shows") { column.text == "Kept plan" }
        column.hoveredLine = PointedLine(text: "Kept plan", occurrence: 0)

        column.close()
        XCTAssertNil(column.hoveredLine)

        column.showText(image)
        column.hoveredLine = PointedLine(text: "Kept plan", occurrence: 0)
        column.showTranslation(image, isImage: true, itemText: nil)
        XCTAssertNil(column.hoveredLine, "The translation column has lines of its own")
    }

    func testASaveThatEndsAfterTheColumnClosedLeavesTheNextOpeningAlone() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        try await keep("Kept plan", of: image, in: store)
        let recorder = Recorder()
        recorder.holdsSaves = true
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) })
        column.showText(image)
        await waitUntil("the kept text shows") { column.text == "Kept plan" }
        defer { recorder.releaseAll() }
        let first = Task { await column.saveAsSnippet() }
        await waitUntil("the save is under way") { recorder.held.count == 1 }
        // One save at a time: one asked for meanwhile saves nothing. One made by mistake goes on, so nothing waits.
        let meanwhile = Task { await column.saveAsSnippet() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.held.count, 1, "One save at a time")
        recorder.releaseSave(1)
        let meanwhileSaid = await meanwhile.value
        XCTAssertNil(meanwhileSaid)

        column.close()
        column.showText(image)
        await waitUntil("the kept text shows again") { column.text == "Kept plan" }
        // The new opening saves on its own, and the first save then ends saying nothing in it.
        let heldBefore = recorder.held.count
        let second = Task { await column.saveAsSnippet() }
        await waitUntil("the second save is under way") { recorder.held.count == heldBefore + 1 }
        recorder.releaseSave(0)
        let firstSaid = await first.value
        XCTAssertNil(firstSaid)
        XCTAssertNil(column.saveMessage)
        recorder.releaseSave(heldBefore)
        let secondSaid = await second.value

        XCTAssertEqual(secondSaid, "Text saved to Snippets")
        XCTAssertEqual(column.saveMessage, "Text saved to Snippets")
        XCTAssertEqual(recorder.saved, ["Kept plan", "Kept plan"])
        XCTAssertEqual(recorder.said.filter { $0 == "Text saved to Snippets" }.count, 1)
    }

    func testClearingSavedResultsReadsTheColumnAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        try await keep("Kept plan", of: image, in: store)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        await waitUntil("the kept text shows") { column.text == "Kept plan" && !column.canStop }
        _ = try await store.removeAll()
        coordinator.forgetSavedResults()

        column.savedResultsCleared()

        await waitUntil("nothing is kept") { column.textColumn == .notStarted }
        XCTAssertNil(recognizer.source(0), "Nothing is read until it is asked for")
    }

    func testStoppingARecognitionLeavesTheTextKeptFromBefore() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        try await keep("Kept plan", of: image, in: store)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        // The column, and the recognition it asked for unless something was made, each read what the store kept: until
        // both have, the request still waits on the store, and there is something to stop.
        await waitUntil("the kept text shows, and nothing waits to be recognized") {
            column.text == "Kept plan" && !column.canStop
        }
        column.extractText()
        _ = try await started(recognizer, 0)
        XCTAssertTrue(column.canStop)

        column.stop()

        await waitUntil("the kept text shows again") {
            column.textColumn == .text("Kept plan", keepsLineBreaks: true, status: .complete)
        }
        XCTAssertFalse(column.canStop)
    }

    func testCopyTakesTheWholeTextOrThePartGivenAndSaysSoForAMoment() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        try await keep("Kept plan", of: image, in: store)
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) })
        XCTAssertFalse(column.copy(), "Nothing to copy while the column is closed")
        column.showText(image)
        await waitUntil("the kept text shows") { column.text == "Kept plan" }

        XCTAssertTrue(column.copy())
        XCTAssertTrue(column.isCopied)
        XCTAssertTrue(column.copy("plan"))

        XCTAssertEqual(recorder.copied, ["Kept plan", "plan"])
        XCTAssertEqual(recorder.said.filter { $0 == "Copied" }.count, 2)
        await waitUntil("the note goes", timeout: .seconds(3)) { !column.isCopied }
        // A clipboard that can't be written says nothing.
        recorder.copyFails = true
        XCTAssertFalse(column.copy())
        XCTAssertFalse(column.isCopied)
        XCTAssertEqual(recorder.said.filter { $0 == "Copied" }.count, 2)
    }

    func testSavingTheTextMakesItASnippetOnceAndSaysSo() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let other = try await insertClip("Diagram", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        try await keep("Kept plan", of: image, in: store)
        try await keep("Kept diagram", of: other, in: store)
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) })
        column.showText(image)
        await waitUntil("the kept text shows") { column.text == "Kept plan" }

        let first = await column.saveAsSnippet()
        let second = await column.saveAsSnippet()

        XCTAssertEqual(first, "Text saved to Snippets")
        XCTAssertEqual(second, "Already in Snippets")
        XCTAssertEqual(column.saveMessage, "Already in Snippets")
        XCTAssertEqual(recorder.saved, ["Kept plan"])
        XCTAssertEqual(Array(recorder.said.suffix(2)), ["Text saved to Snippets", "Already in Snippets"])

        // A save that fails says so, and saves nothing.
        recorder.saveFails = true
        column.follow(other)
        column.showText(other)
        await waitUntil("the other kept text shows") { column.text == "Kept diagram" }
        let failed = await column.saveAsSnippet()
        XCTAssertEqual(failed, "The text couldn't be saved. Try again.")
        XCTAssertEqual(recorder.saved, ["Kept plan"])
    }

    func testNothingIsCopiedOrSavedWhileTheTextIsBeingMade() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) })
        column.showText(image)
        let engine = try await started(recognizer, 0)
        engine.send(.started(info), .delta("Quarterly"))
        await waitUntil("part of it is made") {
            if case .recognizing(let snapshot) = column.textColumn { return snapshot.hasText }
            return false
        }

        XCTAssertNil(column.text)
        XCTAssertFalse(column.copy())
        let saved = await column.saveAsSnippet()

        XCTAssertNil(saved)
        XCTAssertEqual(recorder.copied, [])
        XCTAssertEqual(recorder.saved, [])
    }

    func testAnEndingWithoutTextIsSaidOnceAndWhatTheColumnOpensOnIsOnlyShown() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        XCTAssertNil(column.endingToAnnounce())
        let engine = try await started(recognizer, 0)
        XCTAssertNil(column.endingToAnnounce())

        engine.send(.started(info), .finished(.completed))
        await waitUntil("it found no text") { column.textColumn == .noText }

        XCTAssertEqual(column.endingToAnnounce(), TextColumnWords.noText)
        XCTAssertNil(column.endingToAnnounce(), "Said once")
        XCTAssertTrue(column.isJustMade)
        // Opened again on the same ending, it is only shown.
        column.close()
        column.showText(image)
        XCTAssertNil(column.endingToAnnounce())
    }

    func testWithoutTheLibraryTheColumnShowsNothing() async throws {
        let (controller, _) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let column = LibraryResultColumn(services: { nil })

        column.showText(image)

        XCTAssertNil(column.textColumn)
        XCTAssertFalse(column.copy())
        let saved = await column.saveAsSnippet()
        XCTAssertNil(saved)
    }

    func testEscapeInTheTextClosesTheColumnAndCommandPeriodOnlyStopsARecognition() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let column = LibraryResultColumn(services: { self.services(coordinator) })
        column.showText(image)
        _ = try await started(recognizer, 0)

        XCTAssertFalse(LibraryResultKeys.handle(try key("a", code: kVK_ANSI_A), column), "Text keys are the text's")
        XCTAssertTrue(LibraryResultKeys.handle(try key(".", code: kVK_ANSI_Period, modifiers: .command), column))
        await waitUntil("it stopped") { !column.canStop }
        // With nothing to stop, ⌘. does nothing: one pressed just as a recognition ends never closes the column. ⇧⌘.
        // is ⌘. where the keyboard needs Shift for the full stop.
        XCTAssertTrue(LibraryResultKeys.handle(try key(".", code: kVK_ANSI_Period, modifiers: .command), column))
        XCTAssertTrue(LibraryResultKeys.handle(try key(".", code: kVK_ANSI_Period, modifiers: [.command, .shift]),
                                               column))
        XCTAssertEqual(column.ref, image)
        // Held down, Escape has acted already; with Caps Lock on, it is Escape all the same.
        XCTAssertTrue(LibraryResultKeys.handle(try key("\u{1b}", code: kVK_Escape, isARepeat: true), column))
        XCTAssertEqual(column.ref, image)
        XCTAssertTrue(LibraryResultKeys.handle(try key("\u{1b}", code: kVK_Escape, modifiers: .capsLock), column))
        XCTAssertNil(column.ref)
    }

    // MARK: Translation

    func testTranslatingATextShowsItsTranslationInTheLanguageTranslationsAreMadeIn() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "ja-JP"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let recorder = Recorder()
        recorder.lastUsedTarget = "fr"
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) },
                                         preferredLanguages: { ["en-US"] })
        column.languages.showAgain(in: coordinator)
        await waitUntil("the languages are read") { column.languages.known.count == 3 }

        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")

        XCTAssertEqual(column.showing, .translation)
        XCTAssertNil(column.textColumn)
        let engine = try await startedTranslation(translator, 0)
        await waitUntil("the column is said") { !recorder.said.isEmpty }
        XCTAssertEqual(recorder.said, ["Translation, on this Mac"])
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "fr-FR"), "The last used one")
        engine.send(.started(info), .delta("Note synthétique."), .finished(.completed))
        await waitUntil("the translation is made") {
            column.translationColumn == .translation("Note synthétique.", into: "fr", status: .complete)
        }
        XCTAssertEqual(column.text, "Note synthétique.")
        // Shown again, what was made shows.
        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(1))
    }

    func testChoosingALanguageTranslatesIntoItAndKeepsItForQuickAccessToo() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "ja-JP"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) },
                                         preferredLanguages: { ["en-US"] })
        column.languages.showAgain(in: coordinator)
        await waitUntil("the languages are read") { column.languages.known.count == 3 }
        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")
        try await startedTranslation(translator, 0).send(.started(info), .delta("Synthetic note."),
                                                         .finished(.completed))
        await waitUntil("the first translation is made") { column.text != nil }

        column.chooseLanguage("ja")

        XCTAssertEqual(recorder.lastUsedTarget, "ja")
        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, Locale.Language(identifier: "ja-JP"))
        XCTAssertEqual(column.languageMenu.others.first { $0.isChosen }?.code ?? column.languageMenu.preferred
            .first { $0.isChosen }?.code, "ja")
        // Chosen again while it is made in it, nothing more is asked for.
        column.chooseLanguage("ja")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(2))
    }

    func testTheTextInAnImageIsRecognizedBeforeItIsTranslated() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR"])
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let recorder = Recorder()
        recorder.lastUsedTarget = "fr"
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) },
                                         preferredLanguages: { ["en-US"] })
        column.languages.showAgain(in: coordinator)
        await waitUntil("the languages are read") { column.languages.known.count == 2 }

        column.showTranslation(image, isImage: true, itemText: nil)

        try await started(recognizer, 0).send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        let engine = try await startedTranslation(translator, 0)
        engine.send(.started(info), .delta("Plan trimestriel"), .finished(.completed))
        await waitUntil("the translation is made") {
            column.translationColumn == .translation("Plan trimestriel", into: "fr", status: .complete)
        }
    }

    func testOneColumnShowsAtATimeAndAJobGoesOnWhenItsColumnIsLeft() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR"])
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["en-US"] })
        column.showText(image)
        _ = try await started(recognizer, 0)

        column.showTranslation(image, isImage: true, itemText: nil)

        XCTAssertEqual(column.showing, .translation)
        XCTAssertNil(column.textColumn)
        XCTAssertNotNil(coordinator.job(for: image, operation: .extractText), "The recognition goes on")
        column.showText(image)
        XCTAssertEqual(column.showing, .text)
        XCTAssertNil(column.translationColumn)
    }

    func testATranslationIsCopiedAndSavedAsATranslation() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Note gardée"]),
                                 for: DerivedTextRequest(source: note, operation: .translate, targetLanguage: "fr"))
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) },
                                         preferredLanguages: { ["en-US"] })
        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")
        await waitUntil("the kept translation shows") { column.text == "Note gardée" }
        XCTAssertNil(translator.request(0), "What was kept isn't made again")

        XCTAssertTrue(column.copy())
        let saved = await column.saveAsSnippet()

        XCTAssertEqual(recorder.copied, ["Note gardée"])
        XCTAssertEqual(saved, "Translation saved to Snippets")
        XCTAssertEqual(recorder.saved, ["Note gardée"])
    }

    func testTheColumnIsNamedForWhatMadeTheResultItShows() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed),
                                                    info: GenerationInfo(engine: "Claude Haiku 5.5",
                                                                         model: "claude-haiku-5-5"),
                                                    texts: [.main: "Note gardée"],
                                                    usage: GenerationUsage(inputTokens: 12_000, outputTokens: 1_800)),
                                 for: DerivedTextRequest(source: note, operation: .translate, targetLanguage: "fr"))
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) },
                                         preferredLanguages: { ["en-US"] })

        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")

        await waitUntil("the kept translation shows") { column.text == "Note gardée" }
        XCTAssertEqual(column.engine, .cloud("Claude Haiku 5.5"))
        XCTAssertEqual(column.usage, "13,800 tokens, about $0.002", "What it took, priced as the list prices it")
        XCTAssertEqual(recorder.said, ["Translation, with Claude Haiku 5.5"], "Said once it is read")
        XCTAssertNil(translator.request(0))
    }

    func testTheColumnSaysWhatMadeItsResultAndWhatThatTook() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    translator: ScriptedTranslator())
        let claude = GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5")
        let usage = GenerationUsage(inputTokens: 12_000, outputTokens: 1_800)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: claude,
                                                    texts: [.main: "Note gardée"], usage: usage),
                                 for: DerivedTextRequest(source: note, operation: .translate, targetLanguage: "fr"))
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: claude,
                                                    texts: [.main: "Quarterly plan"], usage: usage),
                                 for: DerivedTextRequest(source: image, operation: .extractText,
                                                         keepsLineBreaks: true))
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["en-US"] })
        let (hosting, window, status) = AccessibilityTree.host(
            LibraryResultColumnView(resultColumn: column, returnFocusToList: {}, openLanguageMenu: { _, _ in },
                                    openEngineMenu: { _, _ in }),
            size: NSSize(width: 480, height: 400))
        defer { window.close() }
        func reads(_ text: String) -> Bool {
            AccessibilityTree.elements(in: hosting).contains(where: AccessibilityTree.reads(text))
        }

        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")

        await waitUntil("the kept translation shows") { column.text == "Note gardée" }
        let translated = "Translated with Claude Haiku 5.5, 13,800 tokens, about $0.002"
        let built = AccessibilityTree.waitUntil { reads(translated) }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        XCTAssertTrue(built, translated)
        XCTAssertTrue(reads("Translation, with Claude Haiku 5.5"))

        column.showText(image)

        await waitUntil("the kept text shows") { column.text == "Quarterly plan" }
        let recognized = TextColumnWords.subtitle(for: try XCTUnwrap(column.textColumn),
                                                  engine: .cloud("Claude Haiku 5.5"), usage: "13,800 tokens, about $0.002")
        XCTAssertTrue(AccessibilityTree.waitUntil { reads(recognized) }, recognized)
    }

    func testTheLibrarysQuestionSaysCommandReturnAnswersIt() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let image = try await insertClip("Screenshot", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(),
                                                    consent: try await consent(answered: []))
        let cloud = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            self.services(coordinator, requestEngine: { _ in .success(cloud) })
        })
        let (hosting, window, status) = AccessibilityTree.host(
            LibraryResultColumnView(resultColumn: column, returnFocusToList: {}, openLanguageMenu: { _, _ in },
                                    openEngineMenu: { _, _ in }),
            size: NSSize(width: 480, height: 400))
        defer { window.close() }
        func sendHelp() -> String? {
            AccessibilityTree.elements(in: hosting)
                .first { AccessibilityTree.attribute(of: $0, "accessibilityIdentifier") as? String == "LibrarySend" }
                .flatMap { AccessibilityTree.attribute(of: $0, "accessibilityHelp") as? String }
        }

        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")

        await waitUntil("the translation column asks") { column.menuQuestion != nil }
        let built = AccessibilityTree.waitUntil { sendHelp() != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        // Return is the text's being edited: ⌘Return answers as Send does.
        XCTAssertEqual(sendHelp(), "Send (⌘Return)")
        column.answerQuestion(send: false)
        column.showText(image)
        await waitUntil("the text column asks") { column.menuQuestion != nil }
        XCTAssertTrue(AccessibilityTree.waitUntil { sendHelp() == "Send (⌘Return)" }, String(describing: sendHelp()))
    }

    func testAFailedCloudRequestOffersSettingsOrThisMacFromTheColumn() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let recorder = Recorder()
        let column = LibraryResultColumn(services: { self.services(coordinator, recorder: recorder) },
                                         preferredLanguages: { ["en-US"] })
        let (hosting, window, status) = AccessibilityTree.host(
            LibraryResultColumnView(resultColumn: column, returnFocusToList: {}, openLanguageMenu: { _, _ in },
                                    openEngineMenu: { _, _ in }),
            size: NSSize(width: 480, height: 400))
        defer { window.close() }
        func button(_ title: String) -> NSObject? {
            AccessibilityTree.elements(in: hosting).first {
                AccessibilityTree.role(of: $0) == .button && AccessibilityTree.name(of: $0) == title
            }
        }
        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")
        _ = try await startedTranslation(translator, 0)
        // Quick access asked a cloud model meanwhile, which had no key to send.
        let french = Locale.Language(identifier: "fr")
        let noKey = ProviderConnections.noKey(for: .anthropic)
        coordinator.translate(note, to: french, using: RefusedEngine(reason: noKey))
        await waitUntil("the column says why") { column.translationColumn?.isFailed == true }

        let built = AccessibilityTree.waitUntil { button("Open Settings › AI") != nil }
        if !built, status != .success {
            throw XCTSkip("Accessibility is not available to the test host (AXError \(status.rawValue))")
        }
        AccessibilityTree.press(try XCTUnwrap(button("Open Settings › AI")))

        XCTAssertEqual(recorder.openedAISettings, 1)
        // Where the provider isn't available, this Mac makes it instead, as the library does.
        let region = GenerationError(kind: .regionUnavailable, message: "Anthropic isn't available in your region.")
        coordinator.translate(note, to: french, using: RefusedEngine(reason: region))
        XCTAssertTrue(AccessibilityTree.waitUntil { button("Use on This Mac") != nil })
        AccessibilityTree.press(try XCTUnwrap(button("Use on This Mac")))
        _ = try await startedTranslation(translator, 1)
        // Where the account has no credit left, its billing page opens in the browser.
        let noCredit = GenerationError(kind: .noCredit, message: "Your Anthropic account has no remaining credit.",
                                       accountPage: AccountPage(provider: .anthropic, kind: .billing))
        coordinator.translate(note, to: french, using: RefusedEngine(reason: noCredit))
        XCTAssertTrue(AccessibilityTree.waitUntil { button("Open Billing") != nil })
        AccessibilityTree.press(try XCTUnwrap(button("Open Billing")))
        XCTAssertEqual(recorder.openedPages, [URL(string: "https://platform.claude.com/settings/billing")!])
    }

    func testWhileAnImagesTextIsReadFirstTheColumnIsCalledByWhatIsToTranslateIt() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["en-US"] })
        column.showTranslation(image, isImage: true, itemText: nil)
        _ = try await started(recognizer, 0)
        await waitUntil("the text is read first") { column.translationColumn?.isRecognizingText == true }
        XCTAssertEqual(column.titleEngine, .onThisMac)

        // Quick access asks for the image's translation with a cloud model meanwhile: it waits for the same text.
        coordinator.translateImageUnlessMade(image, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             translatingWith: SendingImageTranslator())

        await waitUntil("the cloud model is to translate it") { column.titleEngine == .cloud("Claude Haiku 5.5") }
        XCTAssertEqual(column.engine, .onThisMac, "The subtitle names what reads the text")
    }

    func testSwitchingBetweenAnImagesColumnsOnlyShowsWhatEachOpensOn() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR"])
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["en-US"] })
        column.showTranslation(image, isImage: true, itemText: nil)
        XCTAssertNil(column.endingToAnnounce())
        try await started(recognizer, 0).send(.started(info), .finished(.completed))
        await waitUntil("it found no text to translate") {
            if case .noTextInImage? = column.translationColumn { return true }
            return false
        }
        XCTAssertNotNil(column.endingToAnnounce(), "The translation's ending is said")

        column.showText(image)

        XCTAssertEqual(column.textColumn, .noText)
        XCTAssertNil(column.endingToAnnounce(), "Opened on its ending, the text column only shows it")
    }

    func testAnEditedTextKeepsItsTranslationColumnAndOffersToTranslateItAgain() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Note gardée"]),
                                 for: DerivedTextRequest(source: note, operation: .translate, targetLanguage: "fr"))
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["en-US"] })
        column.showTranslation(note, isImage: false, itemText: "Synthetic note.")
        await waitUntil("the kept translation shows") { column.text == "Note gardée" }

        // Saved after an edit, the same item is another version: its translation is to be made again.
        let edited = ContentRef(itemID: note.itemID, facet: note.facet, version: ContentVersion(),
                                digest: Data(repeating: 9, count: 32))
        column.follow(edited, itemText: "Synthetic note, edited.")

        XCTAssertEqual(column.ref, edited)
        XCTAssertEqual(column.showing, .translation)
        await waitUntil("it offers to translate the edited text") { column.translationColumn == .notStarted }
        XCTAssertNil(translator.request(0), "Nothing is translated until asked")
    }

    func testChoosingTheLanguageOfATranslationKeptFromBeforeShowsItWithoutTranslatingAgain() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Note gardée"]),
                                 for: DerivedTextRequest(source: note, operation: .translate, targetLanguage: "fr"))
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["en-US"] })
        column.languages.showAgain(in: coordinator)
        await waitUntil("the languages are read") { column.languages.known.count == 2 }

        column.chooseLanguage("fr", for: note, isImage: false, itemText: "Synthetic note.")

        await waitUntil("the kept translation shows") { column.text == "Note gardée" }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(translator.request(0), "A whole translation in that language was kept")
    }

    func testDownloadingTheLanguagesATranslationNeedsReadsTheMarksAgainAndTranslatesTheItemOnceTheyAre() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "ja-JP"],
                          statuses: [("en", "ja-JP", .needsDownload), ("en", "fr-FR", .needsDownload)])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["ja-JP"] })
        column.languages.showAgain(in: coordinator)
        await waitUntil("the languages are read") { column.languages.known.count == 3 }
        func mark(_ code: String) -> TranslationLanguageMenu.Note? {
            (column.languageMenu.preferred + column.languageMenu.others).first { $0.code == code }?.note
        }
        let english = "The quarterly plan is due on Friday, with the final figures from each team attached to it."
        let pair = TranslationPair(source: Locale.Language(identifier: "en"), target: Locale.Language(identifier: "ja-JP"))
        let missing = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Japanese on this Mac, download both languages.",
                                      pair: pair)
        column.showTranslation(note, isImage: false, itemText: english)
        try await startedTranslation(translator, 0).end(throwing: missing)
        await waitUntil("the translation failed") { column.translationColumn?.languagesToDownload == pair }
        column.readLanguageMarks()
        await waitUntil("the marks are read") { mark("ja") == .notDownloaded && mark("fr") == .notDownloaded }

        // Done without downloading: nothing is translated.
        column.downloadLanguages(pair)
        column.languageDownloadEnded(try XCTUnwrap(column.languageDownload))
        await column.checkingDownloadedPair?.value
        XCTAssertNil(translator.request(1))

        // Asked again, and again before the answer: only the request under way ends.
        column.downloadLanguages(pair)
        let replaced = try XCTUnwrap(column.languageDownload)
        column.downloadLanguages(pair)
        let download = try XCTUnwrap(column.languageDownload)
        XCTAssertEqual(download.pair, pair)
        column.languageDownloadEnded(replaced)
        XCTAssertTrue(column.languageDownload === download)
        // The person downloads English and Japanese: the marks are read again, and the item is translated again, as
        // Try Again translates it.
        translator.script(languages: ["en-US", "fr-FR", "ja-JP"], statuses: [("en", "fr-FR", .needsDownload)])
        column.languageDownloadEnded(download)
        XCTAssertNil(column.languageDownload)
        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, translator.request(0)?.target)
        await waitUntil("the marks are read again") { mark("ja") == nil && mark("fr") == .notDownloaded }
    }

    func testAnAnswerForAnotherItemOrAColumnThatMovedOnTranslatesNothing() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let other = try await insertClip("Second synthetic note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "ja-JP"], statuses: [("en", "ja-JP", .needsDownload)])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["ja-JP"] })
        let pair = TranslationPair(source: Locale.Language(identifier: "en"), target: Locale.Language(identifier: "ja-JP"))
        let missing = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Japanese on this Mac, download both languages.",
                                      pair: pair)
        column.showTranslation(note, isImage: false, itemText: "Quarterly plan")
        try await startedTranslation(translator, 0).end(throwing: missing)
        await waitUntil("the translation failed") { column.translationColumn?.languagesToDownload == pair }

        // Translated meanwhile, as after the languages were downloaded in System Settings: nothing is translated again.
        column.downloadLanguages(pair)
        let meanwhile = try XCTUnwrap(column.languageDownload)
        translator.script(languages: ["en-US", "ja-JP"])
        column.translate()
        try await startedTranslation(translator, 1).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("四半期計画"), .finished(.completed))
        await waitUntil("the translation shows") { column.translationColumn?.languagesToDownload == nil }
        column.languageDownloadEnded(meanwhile)
        await column.checkingDownloadedPair?.value
        XCTAssertNil(translator.request(2), "What the column shows needs nothing")

        // Asked for one item, answered while the column shows another that needs the same languages: nothing is
        // translated for it.
        translator.script(languages: ["en-US", "ja-JP"], statuses: [("en", "ja-JP", .needsDownload)])
        column.translate()
        try await startedTranslation(translator, 2).end(throwing: missing)
        await waitUntil("the translation failed again") { column.translationColumn?.languagesToDownload == pair }
        column.downloadLanguages(pair)
        let asked = try XCTUnwrap(column.languageDownload)
        column.follow(other)
        column.showTranslation(other, isImage: false, itemText: "Second synthetic note")
        try await startedTranslation(translator, 3).end(throwing: missing)
        await waitUntil("the other item's translation failed") { column.translationColumn?.languagesToDownload == pair }
        translator.script(languages: ["en-US", "ja-JP"])
        column.languageDownloadEnded(asked)
        await column.checkingDownloadedPair?.value
        XCTAssertNil(translator.request(4), "Nothing is translated for another item")
    }

    func testTheColumnsDownloadAsksOverTheWindowAndTranslatesOnceTheLanguagesAreDownloaded() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "ja-JP"], statuses: [("en", "ja-JP", .needsDownload)])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["ja-JP"] })
        let (hosting, window, status) = AccessibilityTree.host(
            LibraryResultColumnView(resultColumn: column, returnFocusToList: {}, openLanguageMenu: { _, _ in },
                                    openEngineMenu: { _, _ in }),
            size: NSSize(width: 480, height: 400))
        defer { window.close() }
        func button(_ title: String) -> NSObject? {
            AccessibilityTree.elements(in: hosting).first {
                AccessibilityTree.role(of: $0) == .button && AccessibilityTree.name(of: $0) == title
            }
        }
        let pair = TranslationPair(source: Locale.Language(identifier: "en"), target: Locale.Language(identifier: "ja-JP"))
        let missing = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Japanese on this Mac, download both languages.",
                                      pair: pair)
        column.showTranslation(note, isImage: false, itemText: "Quarterly plan")
        try await startedTranslation(translator, 0).end(throwing: missing)
        await waitUntil("the column says why") { column.translationColumn?.languagesToDownload == pair }
        // Asked, the person downloads both languages. The stand-in never reaches the system's sheet.
        translator.asked = { translator.script(languages: ["en-US", "ja-JP"]) }

        if AccessibilityTree.waitUntil({ button("Download…") != nil }) {
            AccessibilityTree.press(try XCTUnwrap(button("Download…")))
        } else {
            XCTAssertNotEqual(status, .success, "The column offers Download…")
            // Without accessibility, the column is asked as its button asks it: its view still runs the request.
            column.downloadLanguages(pair)
        }

        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.downloadsAsked.count, 1)
        XCTAssertTrue(translator.downloadsAsked.first?.target.isSameLanguage(as: pair.target) == true)
        XCTAssertNil(column.languageDownload)
    }

    func testTheLanguageMenuMarksWhatTranslatingTheItemNeeds() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "ja-JP"], statuses: [("fr", "ja-JP", .needsDownload)])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let column = LibraryResultColumn(services: { self.services(coordinator) }, preferredLanguages: { ["en-US"] })
        column.languages.showAgain(in: coordinator)
        await waitUntil("the languages are read") { column.languages.known.count == 3 }
        let french = "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."

        column.showTranslation(note, isImage: false, itemText: french)
        column.readLanguageMarks()

        await waitUntil("the marks are read") {
            column.languageMenu.others.first { $0.code == "ja" }?.note == .notDownloaded
        }
    }

    // MARK: Helpers

    private func key(_ characters: String, code: Int, modifiers: NSEvent.ModifierFlags = [],
                     isARepeat: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: isARepeat,
                                       keyCode: UInt16(code)))
    }

    /// What the column's copies, saves and announcements came to. With `holdsSaves`, each save waits until the test
    /// lets it go on.
    private final class Recorder {
        var copied: [String] = []
        var saved: [String] = []
        var said: [String] = []
        var copyFails = false
        var saveFails = false
        var holdsSaves = false
        var fixedTarget: String?
        var lastUsedTarget: String?
        var openedAISettings = 0
        var openedPages: [URL] = []
        var held: [CheckedContinuation<Void, Never>] = []
        private var released: Set<Int> = []

        /// Lets the `index`th save go on, where it is waiting still.
        func releaseSave(_ index: Int) {
            guard held.indices.contains(index), released.insert(index).inserted else { return }
            held[index].resume()
        }

        /// Lets every save still waiting go on.
        func releaseAll() { held.indices.forEach(releaseSave) }
    }

    private struct SyntheticSaveFailure: Error {}

    /// What the column reads and acts through: requests go to the engine `requestEngine` gives each task, or one a
    /// person chose a provider for, as `providerEngine` makes it; without them, every request is made on this Mac.
    private func services(_ coordinator: DerivedTextCoordinator, keepsLineBreaks: Bool = true,
                          recorder: Recorder = Recorder(),
                          requestEngine: (@MainActor (DerivedTextOperation)
                              -> Result<(any ChosenEngine)?, GenerationError>)? = nil,
                          providerEngine: (@MainActor (DerivedTextOperation, ProviderPreset.ID)
                              -> Result<any ChosenEngine, GenerationError>)? = nil) -> LibraryResultColumn.Services {
        LibraryResultColumn.Services(
            derivedText: coordinator,
            copyText: { text in
                guard !recorder.copyFails else { return false }
                recorder.copied.append(text)
                return true
            },
            saveSnippet: { text in
                if recorder.holdsSaves { await withCheckedContinuation { recorder.held.append($0) } }
                if recorder.saveFails { throw SyntheticSaveFailure() }
                recorder.saved.append(text)
            },
            keepsLineBreaks: { keepsLineBreaks },
            announce: { recorder.said.append($0) },
            translationTargets: { (recorder.fixedTarget, recorder.lastUsedTarget) },
            keepLastUsed: { recorder.lastUsedTarget = $0 },
            openAISettings: { recorder.openedAISettings += 1 },
            openAccountPage: { recorder.openedPages.append($0) },
            requestEngine: requestEngine,
            providerEngine: providerEngine
        )
    }

    /// What a person is asked before a request goes to a cloud model, from Settings › AI's answers kept in a suite of
    /// the test's own, with Anthropic's synthetic key kept: answered already for the kinds of content in `answered`.
    private func consent(answered: [SentContent], asksEveryTime: Bool = false) async throws -> SendConsent {
        let suiteName = "LibraryResultColumnTests.cloud.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        for content in answered { preferences.remember(content, to: .anthropic) }
        if asksEveryTime { preferences.askBeforeSending = .everyTime }
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                              list: ProvidersStandIn().list)
        _ = try await connections.keep(ProviderListing(key: APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd"),
                                                       provider: .anthropic, models: [], listed: Date()))
        return SendConsent(preferences: preferences, connections: connections)
    }

    /// Whether the column says its latest recognition failed.
    private func saysFailed(_ column: TextColumn?) -> Bool {
        switch column {
        case .failed?, .failedAgain?: true
        default: false
        }
    }

    private func keep(_ text: String, of source: ContentRef, in store: DerivedTextStore) async throws {
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info, texts: [.main: text]),
                                 for: DerivedTextRequest(source: source, operation: .extractText,
                                                         keepsLineBreaks: true))
    }

    private func makeStore() async throws -> (PersistenceController, DerivedTextStore) {
        let directory = SearchTestSupport.directory()
        let controller = try PersistenceController(directory: directory)
        addTeardownBlock {
            try? await controller.close()
            try? FileManager.default.removeItem(at: directory)
        }
        return (controller, DerivedTextStore(controller: controller))
    }

    /// A column whose requests for `operation` go to Anthropic's synthetic model, Settings' choice unless it chooses this
    /// Mac, which a person agreed to send clips to, with this Mac's engines offered beside it, over a synthetic clip,
    /// and `now` as its clock.
    private func makeCloudColumn(_ operation: DerivedTextOperation, settingsChoosesCloud: Bool = true,
                                 now: @escaping () -> Date = { Date() }) async throws -> CloudColumn {
        let (controller, store) = try await makeStore()
        let item = try await insertClip(operation == .translate ? "Quarterly plan" : "Screenshot", into: controller)
        let suiteName = "LibraryResultColumnTests.cloud.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        preferences.remember(operation == .translate ? .text : .image, to: .anthropic)
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                              list: ProvidersStandIn().list)
        _ = try await connections.keep(ProviderListing(key: APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd"),
                                                       provider: .anthropic, models: [], listed: Date()))
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(
            controller, store, recognizer, translator: translator,
            consent: SendConsent(preferences: preferences, connections: connections), now: now)
        let recorder = Recorder()
        let engine = SendingImageTranslator()
        let column = LibraryResultColumn(services: {
            var services = self.services(coordinator, recorder: recorder,
                                         requestEngine: {
                                             .success($0 == operation && settingsChoosesCloud ? engine : nil)
                                         },
                                         providerEngine: { _, _ in .success(engine) })
            services.engineChoices = { task in [
                RequestEngineOption(choice: .onThisMac, title: "On This Mac",
                                    isDefault: task != operation || !settingsChoosesCloud),
                RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5",
                                    isDefault: task == operation && settingsChoosesCloud),
            ] }
            return services
        }, now: now)
        return CloudColumn(column: column, item: item, engine: engine, recognizer: recognizer, translator: translator,
                           recorder: recorder, coordinator: coordinator)
    }

    /// A column whose requests go to a synthetic cloud model, and what it acts through.
    private struct CloudColumn {
        let column: LibraryResultColumn
        let item: ContentRef
        let engine: SendingImageTranslator
        let recognizer: ScriptedRecognizer
        let translator: ScriptedTranslator
        let recorder: Recorder
        let coordinator: DerivedTextCoordinator
    }

    /// Anthropic's answer to too many requests, asking to wait `seconds`.
    private func tooManyRequests(waiting seconds: Int64) -> GenerationError {
        ProviderStream.rateLimited(retryAfter: .seconds(seconds), by: .anthropic)
    }

    private func makeCoordinator(_ controller: PersistenceController, _ store: DerivedTextStore,
                                 _ recognizer: ScriptedRecognizer,
                                 translator: ScriptedTranslator = ScriptedTranslator(),
                                 consent: SendConsent? = nil, now: @escaping () -> Date = { Date() }) async throws
        -> DerivedTextCoordinator {
        let identity = try await controller.identity()
        let coordinator = DerivedTextCoordinator(store: store, identity: identity, recognizer: recognizer,
                                                 translator: translator,
                                                 preferredLanguages: { ["en-US"] },
                                                 image: { _ in throw PreviewLoadError.couldNotDecodeImage },
                                                 text: { _ in "Synthetic text" }, consent: consent, now: now)
        addTeardownBlock { await coordinator.stopAndDrain() }
        return coordinator
    }

    /// A synthetic clip copied a moment ago. The store keeps results for any current item, so a text clip stands in
    /// for an image here.
    private func insertClip(_ text: String, into controller: PersistenceController) async throws -> ContentRef {
        let capture = try ContentStoreFixtures.capture([[("public.utf8-plain-text", Data(text.utf8))]])
        let item = ItemValue(title: text, captureID: capture.id, historyEligible: true, lastCopiedAt: Date(),
                             copyCount: 1)
        try await ContentStoreFixtures.insert(item, capture, into: controller)
        return ContentStoreFixtures.ref(item, capture)
    }

    /// Whether the latest recognition of `source` has ended and its text, if any, has been saved.
    private func hasSettled(_ coordinator: DerivedTextCoordinator, _ source: ContentRef) -> Bool {
        switch coordinator.outcome(for: source, operation: .extractText) {
        case nil, .saving?: false
        default: true
        }
    }

    /// The recognizer's `index`th source, once its job has started reading it.
    private func started(_ recognizer: ScriptedRecognizer, _ index: Int) async throws -> ControlledSource {
        await waitUntil("source \(index) is read") { (recognizer.source(index)?.startCount ?? 0) > 0 }
        return try XCTUnwrap(recognizer.source(index))
    }
}
