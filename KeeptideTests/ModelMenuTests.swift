import XCTest
@testable import Keeptide

/// The model menus Settings shows for a task: the model recommended for it, then every model by series, newest first,
/// each with what a person should know of it. The lists are synthetic.
final class ModelMenuTests: XCTestCase {
    /// 2026-11-11, at the start of the day in UTC.
    private let now = Date(timeIntervalSince1970: 1_794_355_200)

    private func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func menu(_ listed: [RemoteModel]?, from provider: ProviderPreset.ID, for task: DerivedTextOperation,
                      addedByHand: [String] = [], chosen: String? = nil,
                      catalog: [CatalogEntry] = ModelCatalog.entries) -> ModelMenu {
        ModelMenu(listed: listed, from: provider, addedByHand: addedByHand, for: task, chosen: chosen, now: now,
                  catalog: catalog)
    }

    private func titles(_ menu: ModelMenu) -> [String: String] {
        Dictionary(menu.series.flatMap(\.items).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    }

    func testTheRecommendedModelComesFirstThenEachSeriesNewestFirst() {
        let listed = [
            // Made after the newer version and the model itself, so that the order is the versions'.
            RemoteModel(id: "claude-sonnet-5", displayName: "Claude Sonnet 5", created: day(2026, 10, 1)),
            RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", created: day(2026, 8, 1),
                        readsImages: true),
            RemoteModel(id: "claude-x", displayName: "Claude X", created: day(2026, 1, 1)),
            RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", created: day(2026, 8, 1)),
            RemoteModel(id: "claude-haiku-5-5-20260901", displayName: "Claude Haiku 5.5 (September)",
                        created: day(2026, 9, 1)),
            // Made after the September snapshot, though dated before it.
            RemoteModel(id: "claude-haiku-5-5-20260801", displayName: "Claude Haiku 5.5 (August)",
                        created: day(2026, 10, 1)),
            RemoteModel(id: "claude-haiku-5-5-20260815", displayName: "Claude Haiku 5.5 (Mid-August)"),
            RemoteModel(id: "claude-haiku-5-5-20260820", displayName: "Claude Haiku 5.5 (Late August)"),
            RemoteModel(id: "claude-opus-5-5", displayName: "Claude Opus 5.5", created: day(2026, 8, 1)),
            RemoteModel(id: "claude-instant-2", displayName: "Claude Instant 2", created: day(2025, 1, 1)),
            RemoteModel(id: "claude-zeta-1", displayName: "Claude Zeta 1"),
            RemoteModel(id: "claude-y", displayName: "Claude Y", created: day(2026, 3, 1)),
            RemoteModel(id: "claude-q", displayName: "Claude Q"),
            RemoteModel(id: "claude-alpha-1", displayName: "Claude Alpha 1"),
            RemoteModel(id: "claude-p", displayName: "Claude P"),
            RemoteModel(id: "claude-p", displayName: "Claude P, listed again"),
        ]

        let menu = menu(listed, from: .anthropic, for: .translate)

        XCTAssertEqual(menu.recommended,
                       ModelMenu.Item(id: "claude-haiku-5-5", title: "Claude Haiku 5.5 (Recommended)", isEnabled: true,
                                      help: nil))
        XCTAssertEqual(menu.series.map(\.name), ["Haiku", "Sonnet", "Opus", "Alpha", "Instant", "Zeta", "Other Models"],
                       "The catalog's series in its order, then others by name, then models of no series")
        XCTAssertEqual(menu.series.map { $0.items.map(\.id) }, [
            ["claude-haiku-5-5", "claude-haiku-5-5-20260801", "claude-haiku-5-5-20260901", "claude-haiku-5-5-20260820",
             "claude-haiku-5-5-20260815"],
            ["claude-sonnet-5-5", "claude-sonnet-5"],
            ["claude-opus-5-5"],
            ["claude-alpha-1"],
            ["claude-instant-2"],
            ["claude-zeta-1"],
            ["claude-y", "claude-x", "claude-p", "claude-q"],
        ], """
            The highest version first, then the model before its snapshots, then the one made last, then the snapshot \
            dated last; of no series, the one made last, then those whose date isn't known by identifier
            """)
        XCTAssertEqual(menu.series.first?.items.first?.title, "Claude Haiku 5.5",
                       "All Models names each model as it is")
        XCTAssertEqual(titles(menu)["claude-p"], "Claude P", "A model listed twice is listed once")
        XCTAssertNil(menu.missingChoice)
    }

    func testAModelSuggestedInPlaceOfTheRecommendedOneSaysSo() {
        let listed = [RemoteModel(id: "claude-haiku-5-6", displayName: "Claude Haiku 5.6", readsImages: true)]

        let menu = menu(listed, from: .anthropic, for: .translate)

        XCTAssertEqual(menu.recommended?.title, "Claude Haiku 5.6 (Suggested)")
        XCTAssertNil(self.menu([RemoteModel(id: "claude-opus-5-5")], from: .anthropic, for: .translate).recommended,
                     "Nothing is recommended when the list has neither")
    }

    func testWhatAPersonShouldKnowOfAModelIsSaidBesideItsName() {
        let listed = [
            RemoteModel(id: "claude-sonnet-5", displayName: "Claude Sonnet 5", lifecycle: .deprecated,
                        shutDown: day(2026, 12, 1)),
            RemoteModel(id: "claude-opus-5", displayName: "Claude Opus 5", lifecycle: .deprecated),
            RemoteModel(id: "claude-opus-4-8", displayName: "Claude Opus 4.8", shutDown: day(2027, 2, 15)),
        ]
        let openAI = [RemoteModel(id: "gpt-5.4-mini", shutDown: day(2026, 12, 1))]

        let menu = menu(listed, from: .anthropic, for: .translate, addedByHand: ["claude-private-model"])

        XCTAssertEqual(Set(menu.series.flatMap(\.items).map(\.title)), [
            "Claude Sonnet 5 (Retiring Dec 1)", "Claude Opus 5 (Retiring)", "Claude Opus 4.8 (Retiring Feb 15, 2027)",
            "claude-private-model (Added manually)",
        ])
        XCTAssertEqual(titles(self.menu(openAI, from: .openAI, for: .extractText))["gpt-5.4-mini"],
                       "gpt-5.4-mini (Retiring Dec 1, images untested)", "Retiring comes first")
    }

    func testAShutDownIsTheDayItIsInUTCWhereverThisMacIs() {
        let saved = NSTimeZone.default
        addTeardownBlock { NSTimeZone.default = saved }
        NSTimeZone.default = TimeZone(identifier: "Asia/Tokyo")!
        let late = day(2026, 11, 30).addingTimeInterval(20 * 60 * 60)

        let menu = menu([RemoteModel(id: "claude-sonnet-4-6", displayName: "Claude Sonnet 4.6", shutDown: late)],
                        from: .anthropic, for: .translate)

        XCTAssertEqual(titles(menu)["claude-sonnet-4-6"], "Claude Sonnet 4.6 (Retiring Nov 30)",
                       "Dec 1 in Tokyo, but Nov 30 in UTC")
    }

    func testATaskUsesTheModelChosenForItWhileItsMenuOffersIt() {
        let listed = [
            RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true),
            RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", readsImages: false),
            RemoteModel(id: "claude-gone-4", displayName: "Claude Gone 4", lifecycle: .retired),
        ]
        func model(_ chosen: String?, for task: DerivedTextOperation, listed: [RemoteModel]? = listed) -> String? {
            ModelMenu.model(chosen: chosen, for: task, from: .anthropic, listed: listed, now: now)?.displayName
        }

        XCTAssertNil(model(nil, for: .translate), "None chosen")
        XCTAssertEqual(model("claude-haiku-5-5", for: .translate), "Claude Haiku 5.5")
        XCTAssertEqual(model("claude-sonnet-5-5", for: .translate), "Claude Sonnet 5.5")
        // For the text in an image, only a model that may read images.
        XCTAssertNil(model("claude-sonnet-5-5", for: .extractText))
        XCTAssertEqual(model("claude-haiku-5-5", for: .extractText), "Claude Haiku 5.5")
        // Neither one gone nor one the list doesn't have.
        XCTAssertNil(model("claude-gone-4", for: .translate))
        XCTAssertNil(model("claude-unknown-9", for: .translate))
        // Before the models are listed, the one chosen, as the catalog knows it.
        XCTAssertEqual(model("claude-haiku-5-5", for: .translate, listed: nil), "Claude Haiku 5.5")
        let shaped = ModelMenu.model(chosen: "claude-haiku-5-5", for: .translate, from: .anthropic, listed: nil, now: now)
        XCTAssertEqual(shaped?.outputLimit, ModelCatalog.outputLimit)
    }

    func testTheModelATaskUsesIsShapedAsItsProvidersListSays() {
        let listed = [RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5 (Listed)", maxOutputTokens: 8_192,
                                  readsImages: true, thinkingTypes: [.disabled, .adaptive], efforts: [.low, .high])]

        let model = ModelMenu.model(chosen: "claude-haiku-5-5", for: .translate, from: .anthropic, listed: listed,
                                    now: now)

        XCTAssertEqual(model?.displayName, "Claude Haiku 5.5 (Listed)")
        XCTAssertEqual(model?.outputLimit, 8_192)
        XCTAssertEqual(model?.thinking, .disabled)
        XCTAssertEqual(model?.effort, .low)
    }

    func testBeforeTheListAModelTheCatalogSaysReadsNoImagesDoesntReadTextInAnImage() {
        let catalog = [CatalogEntry(provider: .anthropic, id: "claude-plain-1", displayName: "Claude Plain 1",
                                    readsImages: false)]
        XCTAssertNil(ModelMenu.model(chosen: "claude-plain-1", for: .extractText, from: .anthropic, listed: nil,
                                     now: now, catalog: catalog))
        XCTAssertEqual(ModelMenu.unavailable(chosen: "claude-plain-1", for: .extractText, from: .anthropic,
                                             listed: nil, now: now, catalog: catalog).message,
                       "Claude Plain 1 doesn't read images. Choose another model in Settings › AI.")
        XCTAssertEqual(ModelMenu.model(chosen: "claude-plain-1", for: .translate, from: .anthropic, listed: nil,
                                       now: now, catalog: catalog)?.displayName, "Claude Plain 1")
    }

    func testTextInAnImageGoesOnlyToAModelThatMayReadImages() {
        let listed = [
            RemoteModel(id: "gpt-6-luna", created: day(2026, 6, 1)),
            RemoteModel(id: "gpt-5.4-mini", created: day(2026, 3, 17)),
            RemoteModel(id: "o3", created: day(2025, 4, 16)),
        ]
        let claude = [RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", readsImages: false)]

        let openAI = menu(listed, from: .openAI, for: .extractText, addedByHand: ["gpt-private"])
        let anthropic = menu(claude, from: .anthropic, for: .extractText)

        XCTAssertEqual(openAI.recommended?.title, "GPT-6 Luna (Recommended)")
        let items = Dictionary(uniqueKeysWithValues: openAI.series.flatMap(\.items).map { ($0.id, $0) })
        XCTAssertEqual(items["gpt-6-luna"]?.title, "GPT-6 Luna", "The catalog knows it reads images")
        XCTAssertEqual(items["gpt-5.4-mini"]?.title, "gpt-5.4-mini (Images untested)")
        XCTAssertEqual(items["gpt-private"]?.title, "gpt-private (Added manually, images untested)")
        let sonnet = anthropic.series.flatMap(\.items).first
        XCTAssertEqual(sonnet, ModelMenu.Item(id: "claude-sonnet-5-5", title: "Claude Sonnet 5.5 (Can't read images)",
                                              isEnabled: false, help: "This model doesn't accept images."),
                       "Said in its name too, for those who don't see its help")
        let noImages = [RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: false)]
        XCTAssertEqual(menu(noImages, from: .anthropic, for: .translate).recommended?.id, "claude-haiku-5-5")
        XCTAssertNil(menu(noImages, from: .anthropic, for: .extractText).recommended,
                     "A model isn't recommended for text in an image it can't read")
        let forTranslation = menu(claude, from: .anthropic, for: .translate).series.flatMap(\.items).first
        XCTAssertEqual(forTranslation?.isEnabled, true, "A model that doesn't read images still translates")
        XCTAssertEqual(forTranslation?.title, "Claude Sonnet 5.5")
        XCTAssertEqual(menu(listed, from: .openAI, for: .translate).series.flatMap(\.items).map(\.title).contains {
            $0.contains("Images untested")
        }, false, "Only a menu for text in an image says so")
    }

    func testOpenAIsModelsMadeForOtherWorkArentListed() {
        let ids = [
            "gpt-6-luna", "gpt-5.4-mini", "o3", "gpt-image-2", "chatgpt-image-latest", "dall-e-3", "sora-2",
            "text-embedding-3-small", "tts-1", "gpt-4o-mini-tts", "whisper-1", "gpt-4o-transcribe", "gpt-realtime",
            "gpt-4o-realtime-preview", "gpt-audio-mini", "gpt-4o-search-preview", "gpt-4o-mini-search-preview",
            "omni-moderation-latest",
            "babbage-002", "davinci-002", "gpt-3.5-turbo-instruct", "computer-use-preview", "o3-deep-research",
            "o4-mini-deep-research-2025-06-26", "ft:gpt-4o-mini-2024-07-18:acme:my-audio-notes:AbC12",
            "ft:davinci-002:acme::AbC12",
        ]

        let menu = menu(ids.map { RemoteModel(id: $0) }, from: .openAI, for: .translate,
                        addedByHand: ["gpt-image-tuned", "gpt-4o-search-preview"])

        XCTAssertEqual(Set(menu.series.flatMap(\.items).map(\.id)), [
            "gpt-6-luna", "gpt-5.4-mini", "o3", "ft:gpt-4o-mini-2024-07-18:acme:my-audio-notes:AbC12",
            "gpt-image-tuned", "gpt-4o-search-preview",
        ], """
            A fine-tune is judged by the model it was made from, not its name; a model added by hand is listed \
            whatever its name, even when its provider lists it too
            """)
        let claude = self.menu([RemoteModel(id: "claude-image-reader")], from: .anthropic, for: .translate)
        XCTAssertEqual(claude.series.flatMap(\.items).map(\.id), ["claude-image-reader"], "Only OpenAI's list has them")
        let catalog = ModelCatalog.entries + [CatalogEntry(provider: .openAI, id: "gpt-image-writer",
                                                           displayName: "GPT Image Writer")]
        XCTAssertEqual(self.menu([RemoteModel(id: "gpt-image-writer")], from: .openAI, for: .translate,
                                 catalog: catalog).series.flatMap(\.items).map(\.title), ["GPT Image Writer"],
                       "A model the catalog knows is listed whatever its name")
    }

    func testModelsNamedAlikeAreToldApartByTheirIdentifiers() {
        let listed = [
            RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", created: day(2026, 8, 1),
                        readsImages: true),
            RemoteModel(id: "claude-haiku-5-5-20260801", displayName: "Claude Haiku 5.5", created: day(2026, 8, 1)),
            RemoteModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5"),
        ]

        let menu = menu(listed, from: .anthropic, for: .translate)

        XCTAssertEqual(titles(menu), [
            "claude-haiku-5-5": "Claude Haiku 5.5 (claude-haiku-5-5)",
            "claude-haiku-5-5-20260801": "Claude Haiku 5.5 (claude-haiku-5-5-20260801)",
            "claude-sonnet-5-5": "Claude Sonnet 5.5",
        ])
        XCTAssertEqual(menu.recommended?.title, "Claude Haiku 5.5 (Recommended, claude-haiku-5-5)")
        let catalog = [CatalogEntry(provider: .anthropic, id: "Claude-Mixed", displayName: "Claude Mixed",
                                    recommended: [.translate])]
        let mixed = self.menu([RemoteModel(id: "Claude-Mixed", displayName: "Claude Same"),
                               RemoteModel(id: "claude-other", displayName: "Claude Same")],
                              from: .anthropic, for: .translate, catalog: catalog)
        XCTAssertEqual(mixed.recommended?.title, "Claude Same (Recommended, Claude-Mixed)", "An identifier as it is")
    }

    func testAChoiceTheMenuDoesntOfferIsShownAsSuch() {
        let listed = [RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true)]

        let gone = menu(listed, from: .anthropic, for: .translate, chosen: "claude-haiku-4-5")

        XCTAssertEqual(gone.missingChoice,
                       ModelMenu.Item(id: "claude-haiku-4-5", title: "claude-haiku-4-5 (No longer available)",
                                      isEnabled: false, help: "Choose another model."))
        XCTAssertEqual(menu(listed, from: .anthropic, for: .translate, chosen: "claude-sonnet-5").missingChoice?.title,
                       "Claude Sonnet 5 (No longer available)", "By the name the catalog knows")
        XCTAssertNil(menu(listed, from: .anthropic, for: .translate, chosen: "claude-haiku-5-5").missingChoice)
        XCTAssertEqual(menu([RemoteModel(id: "gpt-image-2")], from: .openAI, for: .translate,
                            chosen: "gpt-image-2").missingChoice?.title,
                       "gpt-image-2 (Not supported)", "Listed, but not for this")
    }

    func testBeforeTheModelsAreListedTheChoiceIsShownAsItIs() {
        let menu = menu(nil, from: .anthropic, for: .translate, addedByHand: ["claude-private-model"],
                        chosen: "claude-haiku-5-5")

        XCTAssertEqual(menu.missingChoice,
                       ModelMenu.Item(id: "claude-haiku-5-5", title: "Claude Haiku 5.5", isEnabled: true, help: nil),
                       "Not said to be gone before the list says so")
        XCTAssertEqual(menu.series.flatMap(\.items).map(\.id), ["claude-private-model"])
        XCTAssertNil(menu.recommended)
    }

    func testEachChoiceIsFoundAsTheMenuShowsIt() {
        let listed = [
            RemoteModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", readsImages: true),
            RemoteModel(id: "claude-opus-5-5", displayName: "Claude Opus 5.5"),
        ]

        let menu = menu(listed, from: .anthropic, for: .translate, chosen: "claude-gone")

        XCTAssertEqual(menu.item(for: "claude-haiku-5-5")?.title, "Claude Haiku 5.5 (Recommended)")
        XCTAssertEqual(menu.item(for: "claude-opus-5-5")?.title, "Claude Opus 5.5")
        XCTAssertEqual(menu.item(for: "claude-gone")?.title, "claude-gone (No longer available)")
        XCTAssertNil(menu.item(for: "claude-other"))
    }
}
