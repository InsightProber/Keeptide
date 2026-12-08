import AppKit
import Observation

@MainActor @Observable
final class CaptureSession {
    private(set) var preferences: CapturePreferences
    private(set) var recent: [ItemSummary] = []
    /// Where Translate automatically is on, the languages a new text is translated into: the one fixed in Settings and
    /// the one last used, by their codes; nil where it is off. The app gives it from quick access's preferences.
    var automaticTranslation: (@MainActor () -> (fixed: String?, lastUsed: String?)?)?
    /// Loads the previews of links: a copied link's at once. Nil where the app gives none, as in tests.
    @ObservationIgnored var linkPreviews: LinkPreviewCenter?
    /// Where Extract text automatically is on, whether the text recognized in a new image keeps its line breaks; nil
    /// where it is off. The app gives it from quick access's preferences.
    var automaticExtraction: (@MainActor () -> Bool?)?
    private(set) var isReady = false
    private(set) var libraryWorkspace: LibraryWorkspace?
    private(set) var maintenance: LibraryMaintenance?
    private(set) var libraryInitializationError: String?
    private(set) var actionMessage: String?
    private var message: String?
    private var monitor: PasteboardMonitor?
    @ObservationIgnored private var queueCopyAllowedTarget: String?
    @ObservationIgnored private var controller: PersistenceController?
    @ObservationIgnored private var pasteboard: NSPasteboard?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var initializing = false
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    /// Every copy goes through this service; nil until the store opens.
    @ObservationIgnored private(set) var pasteService: PasteService?
    private(set) var pasteQueue: PasteQueueSession?
    @ObservationIgnored private(set) var pasteQueueCoordinator: PasteQueueCoordinator?
    private(set) var templateUseCoordinator: TemplateUseCoordinator?
    var onTemplateUseRequested: (@MainActor (TemplateUseCoordinator) -> Void)?
    /// What the strip shows of each clip is read through this; nil until the store opens.
    @ObservationIgnored private(set) var previewService: PreviewService?
    /// Local file authorization belongs to the exact store generation opened by this session.
    @ObservationIgnored private(set) var fileAccessStore: FileAccessStore?
    @ObservationIgnored private(set) var fileAccessIdentity: StoreIdentity?
    @ObservationIgnored private(set) var usageStore: LocalUsageStore?
    /// Makes text recognized in images and translations, and keeps them beside their items, for the store generation
    /// opened by this session; nil until the store opens. The panel and the library show what it makes.
    @ObservationIgnored private(set) var derivedText: DerivedTextCoordinator?
    /// Recognize Existing Images… for the library open now; nil without one.
    @ObservationIgnored private(set) var existingImages: ExistingImageRecognition?
    /// Clear Saved Results… for the library open now; nil without one.
    @ObservationIgnored private(set) var savedResults: SavedResultsClearing?
    /// Where the library open now keeps text recognized in images and translations.
    @ObservationIgnored private var derivedTextStore: DerivedTextStore?
    /// Quick access hears that every saved result was cleared, to read what it shows of them again.
    @ObservationIgnored var onSavedResultsCleared: (@MainActor () -> Void)?
    /// The engine each of a person's requests goes to, as Settings › AI chose it, for the library open now: made from
    /// what the session asks with (`sendConsent`), so that a question and the request it asks about go by the same
    /// key. Nil without a library, or without anything to ask with.
    @ObservationIgnored private(set) var requestEngines: RequestEngines?
    /// Whether recognized text keeps the image's line breaks, as Settings has it now.
    @ObservationIgnored var keepsLineBreaks: @MainActor () -> Bool = { true }
    /// Local export is bound to the exact store identity opened by this session.
    private(set) var exportCoordinator: ExportCoordinator?
    /// Called when the store-backed services appear or go away.
    @ObservationIgnored var onServicesChanged: (@MainActor () -> Void)?
    /// A capture or recorded history use may have changed the order in Quick Access.
    @ObservationIgnored var onRecentClipsChanged: (@MainActor () -> Void)?
    /// Called after the Library changed the collections.
    @ObservationIgnored var onCollectionsChanged: (@MainActor () -> Void)?
    /// Search over the local index; nil until the store opens. No UI uses it yet.
    @ObservationIgnored private(set) var searchService: SearchService?
    @ObservationIgnored private var searchIndex: SQLiteSearchIndex?
    @ObservationIgnored private var searchStatus: SearchIndexStatus?
    @ObservationIgnored private var historyConsumer: HistoryConsumer?
    /// Moves collections to where this version keeps them, after an upgrade; nil when there is nothing to move.
    @ObservationIgnored private var collectionsUpdate: Task<Void, Never>?
    /// What direct paste asks of the system. Every paste service this session makes uses it.
    @ObservationIgnored private let directPaste: DirectPasteSystem
    /// A clipboard a test gives in place of the real one. Without it, the session reads the clipboard its library
    /// records.
    @ObservationIgnored private let clipboardReader: (any SnapshotReading)?
    @ObservationIgnored private let sourceApplication: () -> String?
    /// What translates on this Mac; the system's own unless a test gives one.
    @ObservationIgnored private let translator: (any TranslationEngine)?
    /// What recognizes text on this Mac; Vision unless a test gives one.
    @ObservationIgnored private let recognizer: (any TextRecognitionEngine)?
    /// What a person is asked before a request of theirs goes to a cloud model, given to each library's text and
    /// translations as the library opens: set before `initialize` or `open`, as a library already open keeps what it
    /// was given. Without it, nothing goes to a cloud model.
    @ObservationIgnored var sendConsent: SendConsent?
    /// An app-level preference object is injected before asynchronous store initialization so Settings, onboarding,
    /// and the monitor keep one identity. Legacy tests that do not inject one still adopt the selected test/QA suite.
    @ObservationIgnored private var keepsPreferenceIdentity: Bool
    #if DEBUG
    /// The manual paste QA run's throwaway library and preferences, removed at shutdown.
    @ObservationIgnored private var manualPasteQASession: ManualPasteQASession?
    #endif

    /// Why new copies are not kept, while that is so, which quick access, the menu bar and the Library say; nil while
    /// they are kept, and while the library is still opening, since Keeptide keeps them as it opens. The system may
    /// deny Keeptide the clipboard, or the disk be full, until a new copy is kept; or the library could not open, or
    /// stopped working, until Keeptide reopens.
    var captureNotice: String? {
        #if DEBUG
        // The QA session keeps no copies, and says so, so that it is never taken for the user's own.
        if manualPasteQASession != nil { return "Manual paste QA — new copies are not kept" }
        #endif
        switch monitor?.state {
        case .interrupted(let reason)?, .failed(let reason)?: return reason
        default: return isReady ? nil : message
        }
    }

    var contentRepository: ContentRepository? { controller.map { ContentRepository(controller: $0) } }
    /// How System Settings lets Keeptide paste on this Mac, known with or without a library.
    var directPasteSetup: DirectPasteSetup { directPaste.setup }
    var libraryService: LibraryService? { controller.map { LibraryService(controller: $0) } }
    var collectionService: CollectionService? { controller.map { CollectionService(controller: $0) } }

    /// `directPaste` stays `.unavailable` everywhere but in the app delegate, and `clipboardReader` reads the real
    /// clipboard everywhere but in tests: tests use fakes.
    init(preferences: CapturePreferences? = nil,
         pasteboard: NSPasteboard? = nil,
         directPaste: DirectPasteSystem = .unavailable,
         clipboardReader: (any SnapshotReading)? = nil,
         sourceApplication: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
         translator: (any TranslationEngine)? = nil,
         recognizer: (any TextRecognitionEngine)? = nil) {
        self.preferences = preferences ?? CapturePreferences()
        keepsPreferenceIdentity = preferences != nil
        self.pasteboard = pasteboard
        self.directPaste = directPaste
        self.clipboardReader = clipboardReader
        self.sourceApplication = sourceApplication
        self.translator = translator
        self.recognizer = recognizer
    }

    /// Once application-level UI observes this session, its preference reference must remain stable. Launch wiring
    /// injects the correct user/test/QA suite before calling this; direct legacy test sessions can still adopt a suite.
    func preservePreferenceIdentity() {
        keepsPreferenceIdentity = true
    }

    /// Opens the library that the launch chooses (`CaptureLibrary.choose`).
    func initialize(testSessionID: UUID? = nil, cleanupTestSession: Bool = false,
                    seedSyntheticClips: Bool = false, seedSyntheticSnippets: Bool = false,
                    manualPasteQA: Bool = false, fakeTextRecognition: Bool = false) async {
        guard !isReady, !initializing else { return }
        let library: CaptureLibrary?
        do {
            library = try CaptureLibrary.choose(testSessionID: testSessionID, manualPasteQA: manualPasteQA,
                                                userLibrary: CaptureLibrary.userLibraryDirectory())
        } catch {
            message = "The local library could not be opened."
            return
        }
        // A Release build asked for the manual paste QA session chooses nothing, and nothing opens; nor does a test
        // process without a test session.
        guard let library else { return }
        await open(library, cleanupTestSession: cleanupTestSession, seedSyntheticClips: seedSyntheticClips,
                   seedSyntheticSnippets: seedSyntheticSnippets,
                   fakeTextRecognition: fakeTextRecognition)
    }

    #if DEBUG
    /// Builds the two real, store-backed queue entries used by the opt-in physical Command-V acceptance run. The
    /// capture-test library is already isolated, and these memos therefore never appear in ordinary user state.
    func preparePhysicalQueueQA() async -> Bool {
        guard isReady, let library = libraryService, let queue = pasteQueue, queue.isWindowVisible(),
              queue.entries.isEmpty else { return false }
        let generation = queue.requestGeneration
        do {
            for value in ["A", "C"] {
                let ref = try await library.create(MemoDraft(title: "Physical Queue \(value)", body: value))
                let snapshot = try await library.editingSnapshot(ref)
                guard queue.acceptsRequest(generation: generation) else { return false }
                queue.enqueue(PasteQueueEntry(
                    storeIdentity: queue.storeIdentity, ref: ref, expectedKind: .text,
                    expectedMemoKind: snapshot.kind, memoFingerprint: snapshot.memoFingerprint,
                    displayTitle: value, source: .manual
                ))
            }
            return queue.entries.map(\.displayTitle) == ["A", "C"]
        } catch {
            if queue.acceptsRequest(generation: generation) { queue.clear() }
            return false
        }
    }
    #endif

    #if DEBUG
    /// Opens a manual paste QA library without choosing from launch flags, as a test does. It is the only library a
    /// test can open directly: the user's library records the general clipboard. It copies to the clipboard the
    /// session was made with, if any, which a test gives it, and otherwise to the general one.
    func open(manualPasteQA session: ManualPasteQASession) async {
        await open(.manualPasteQA(session))
    }
    #endif

    /// Opens `library`: its store, search index and paste service, and the recording of the clipboard where the
    /// library records.
    private func open(_ library: CaptureLibrary, cleanupTestSession: Bool = false,
                      seedSyntheticClips: Bool = false, seedSyntheticSnippets: Bool = false,
                      fakeTextRecognition: Bool = false) async {
        guard !isReady, !initializing else { return }
        initializing = true
        defer { initializing = false }
        do {
            let directory = library.directory
            let board: NSPasteboard
            switch library {
            case .test(let configuration):
                let defaults = UserDefaults(suiteName: configuration.preferencesSuite)!
                board = NSPasteboard(name: .init(configuration.pasteboardName))
                if cleanupTestSession {
                    if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
                    defaults.removePersistentDomain(forName: configuration.preferencesSuite)
                    board.releaseGlobally()
                    #if DEBUG
                    configuration.releasePhysicalQueueQAPasteboards()
                    #endif
                    message = "Test session removed"
                    return
                }
                if !keepsPreferenceIdentity {
                    preferences = CapturePreferences(defaults: defaults)
                }
            #if DEBUG
            case .manualPasteQA(let qa):
                // Its own library and preferences, never the user's. Pastes go to the general clipboard, where the
                // app in front reads them; nothing records it in this session. A test gives the session a clipboard
                // of its own when it makes it.
                manualPasteQASession = qa
                if !keepsPreferenceIdentity {
                    preferences = CapturePreferences(defaults: UserDefaults(suiteName: qa.preferencesSuite)!)
                }
                board = pasteboard ?? .general
            #endif
            case .user:
                board = .general
            }
            let textLinksSince = preferences.textLinksSince()
            let store = try await Task.detached(priority: .userInitiated) {
                try PersistenceController(directory: directory, textLinksSince: textLinksSince)
            }.value
            do { _ = try await StoreSafetyGate(controller: store).permit(.write) }
            catch {
                try? await store.close()
                message = "The library requires recovery before it can keep new copies."
                return
            }
            let storeIdentity: StoreIdentity
            do {
                storeIdentity = try await store.identity()
            } catch {
                try? await store.close()
                throw error
            }
            #if DEBUG
            switch library {
            case .test where seedSyntheticClips:
                try await SyntheticClipSeeder.seed(into: store)
                if seedSyntheticSnippets { try await SyntheticClipSeeder.seedSnippets(into: store) }
            case .manualPasteQA: try await SyntheticClipSeeder.seed(ManualPasteQASession.clips(), into: store)
            default: break
            }
            #endif
            controller = store
            let pasteQueue = PasteQueueSession(storeIdentity: storeIdentity)
            self.pasteQueue = pasteQueue
            // In the background, away from the main actor and alongside capture: reads see the same collections
            // before, during and after it, and the Library says it is at work until it ends.
            let backfill = CollectionMembershipBackfill(controller: store)
            if (try? await backfill.isNeeded()) == true {
                collectionsUpdate = Task.detached(priority: .utility) { _ = try? await backfill.run() }
            }
            let read: @Sendable (ContentRef) async throws -> ResolvedContent = { ref in
                try Task.checkCancellation()
                return try await ContentRepository(controller: store).read(ref)
            }
            pasteboard = board
            queueCopyAllowedTarget = library.directPasteOnlyTo
            let monitor = library.recordsClipboard
                ? PasteboardMonitor(reader: clipboardReader ?? SnapshotReader(pasteboard: board),
                                    service: CaptureService(controller: store), preferences: preferences,
                                    sourceApp: sourceApplication,
                                    matchesOwnWrite: { $0.matches(pasteboard: board) },
                                    collectionGeneration: { [weak pasteQueue] in
                                        pasteQueue?.captureObservationGeneration
                                    })
                : nil
            monitor?.onCapture = { [weak self] in await self?.captured($0) }
            // Associate changes made before opening the queue with history, even between polling ticks.
            pasteQueue.willStartCollecting = { [weak monitor] in monitor?.observeCurrentCopy() }
            monitor?.onCapturedObservation = { [weak self] result, generation in
                await self?.enqueueCaptured(result, observationGeneration: generation)
            }
            // Only reopening Keeptide brings the library back. Until then, the monitor says why it stopped.
            monitor?.onUnavailable = { [weak self] in self?.isReady = false }
            monitor?.onStorageFull = { [weak self] in await self?.recoverFromDiskPressure() }
            if let monitor {
                foregroundObserver = NSWorkspace.shared.notificationCenter.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
                ) { [weak monitor] notification in
                    let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    let identifier = application?.bundleIdentifier
                    MainActor.assumeIsolated { monitor?.foregroundApplicationChanged(to: identifier) }
                }
            }
            self.monitor = monitor
            let usage = LocalUsageStore(controller: store)
            let fileAccess = FileAccessStore(controller: store)
            usageStore = usage
            fileAccessStore = fileAccess
            fileAccessIdentity = storeIdentity
            exportCoordinator = .production(
                exporter: ExportService(controller: store, expecting: storeIdentity)
            )
            let derivedTextStore = DerivedTextStore(controller: store)
            let templateLibrary = LibraryService(controller: store)
            let pasteService = PasteService(pasteboard: board, read: read,
                                        recordUse: { @MainActor [weak self] receipt in
                                            try await usage.record(receipt)
                                            if receipt.ref.facet == .history, self?.controller === store {
                                                self?.onRecentClipsChanged?()
                                            }
                                        },
                                        didWrite: { [weak monitor] in monitor?.suppressOwnWrite($0) },
                                        system: directPaste, directPasteOnlyTo: library.directPasteOnlyTo,
                                        readDerivedText: { try await derivedTextStore.result(for: $0, operation: $1) },
                                        validateTemplate: { paste in
                                            guard let snapshot = try await templateLibrary.readTemplate(
                                                paste.source, expecting: storeIdentity,
                                                memoFingerprint: paste.memoFingerprint
                                            ) else { return false }
                                            return (try? snapshot.template.render(values: paste.values)) == paste.text
                                        })
            self.pasteService = pasteService
            let templateUseCoordinator = TemplateUseCoordinator(library: templateLibrary, paste: pasteService)
            self.templateUseCoordinator = templateUseCoordinator
            // A background queue shortcut has no trustworthy local Return down/up stream. Terminal delivery therefore
            // keeps the coordinator's nil key-state provider and safely falls back to copying without removing.
            let pasteQueueCoordinator = PasteQueueCoordinator(
                queue: pasteQueue, paste: pasteService, validate: { entry in
                    guard entry.storeIdentity == storeIdentity else { return false }
                    if entry.ref.facet == .memo {
                        guard let snapshot = try? await LibraryService(controller: store).editingSnapshot(entry.ref)
                        else { return false }
                        return snapshot.kind == entry.expectedMemoKind
                            && snapshot.memoFingerprint == entry.memoFingerprint
                    }
                    guard let content = try? await ContentRepository(controller: store).read(entry.ref)
                    else { return false }
                    let kind = ContentKind.classify(
                        typeIdentifiers: content.representations.map(\.typeIdentifier),
                        hasLocalReference: content.representations.contains { $0.storage == .localReference }
                    )
                    return kind == entry.expectedKind
                }
            )
            pasteQueueCoordinator.useTemplate = { [weak templateUseCoordinator, weak pasteQueueCoordinator]
                entry, use, dismiss in
                guard let templateUseCoordinator, let pasteQueueCoordinator else { return }
                guard let session = pasteQueueCoordinator.beginTemplateSession(
                    useID: use.id, target: use.target
                ) else { return }
                let terminalReturnCheck: (@MainActor () -> Bool?)? = if use.target?.isTerminal == true {
                    { pasteQueueCoordinator.returnIsDownForTerminalPaste() }
                } else {
                    nil
                }
                Task { @MainActor in
                    await templateUseCoordinator.begin(
                        ref: entry.ref, expecting: entry.storeIdentity,
                        memoFingerprint: entry.memoFingerprint, session: session,
                        delivery: use.action == .paste ? .paste : .copy,
                        scope: .pasteQueue(useID: use.id),
                        returnIsDown: terminalReturnCheck, dismiss: dismiss
                    ) { outcome in
                        if let outcome {
                            pasteQueueCoordinator.finishTemplate(useID: use.id, outcome: outcome)
                        } else {
                            pasteQueueCoordinator.cancelTemplate(useID: use.id)
                        }
                    }
                    guard pasteQueueCoordinator.queue.accepts(useID: use.id) else {
                        _ = templateUseCoordinator.cancel(scope: .pasteQueue(useID: use.id))
                        return
                    }
                    if case .filling = templateUseCoordinator.phase {
                        self.onTemplateUseRequested?(templateUseCoordinator)
                    } else if case .confirming = templateUseCoordinator.phase {
                        self.onTemplateUseRequested?(templateUseCoordinator)
                    } else if case .failed = templateUseCoordinator.phase {
                        self.onTemplateUseRequested?(templateUseCoordinator)
                    }
                }
            }
            pasteQueueCoordinator.onStopActiveUse = { [weak templateUseCoordinator] useID in
                _ = templateUseCoordinator?.cancel(scope: .pasteQueue(useID: useID))
            }
            self.pasteQueueCoordinator = pasteQueueCoordinator
            let preview = PreviewService(
                read: read,
                fileReferences: { ref in
                    try await fileAccess.filePreviewReferences(for: ref, expecting: storeIdentity)
                }
            )
            previewService = preview
            // Text is recognized in the image at its full size, never in a card's thumbnail.
            var recognizer: any TextRecognitionEngine = self.recognizer ?? VisionTextRecognitionEngine()
            #if DEBUG
            // Only a UI test session's library, and only when asked for.
            if fakeTextRecognition, case .test = library { recognizer = FakeTextRecognitionEngine() }
            #endif
            let onThisMac = translator ?? OnDeviceTranslationEngine()
            // A cloud model translates into the languages the language menu lists, which are this Mac's.
            requestEngines = sendConsent.map { consent in
                RequestEngines(preferences: consent.preferences, connections: consent.connections,
                               languages: { await onThisMac.supportedLanguages() })
            }
            derivedText = DerivedTextCoordinator(
                store: derivedTextStore, identity: storeIdentity, recognizer: recognizer,
                translator: onThisMac,
                image: { ref in
                    guard let original = try await preview.originalImage(for: ref) else {
                        throw PreviewLoadError.couldNotDecodeImage
                    }
                    return original.image
                },
                backgroundImage: { ref in
                    guard let scaled = try await preview.originalImage(
                        for: ref, maximumPixelCount: DerivedTextCoordinator.backgroundPixelLimit(for:)
                    ) else { throw PreviewLoadError.couldNotDecodeImage }
                    return scaled.image
                },
                // A clip's text is translated as it pastes as plain text.
                text: { ref in try PasteboardWriter.plainText(try await read(ref)) }, consent: sendConsent)
            self.derivedTextStore = derivedTextStore
            savedResults = SavedResultsClearing { [weak self] in
                guard let self else { throw CancellationError() }
                return try await clearSavedResults()
            }
            if let coordinator = derivedText {
                existingImages = ExistingImageRecognition(services: ExistingImageRecognition.Services(
                    images: { try await derivedTextStore.imagesWithoutText() },
                    read: { [weak coordinator] ref, keepsLineBreaks in
                        await coordinator?.readExistingImage(ref, keepingLineBreaks: keepsLineBreaks) ?? .unavailable
                    },
                    stopReading: { [weak coordinator] in coordinator?.stopReadingExistingImages() },
                    keepsLineBreaks: { [weak self] in self?.keepsLineBreaks() ?? true },
                    powerHold: { BackgroundPower.current() }
                ))
            }
            await startSearch(store: store, directory: directory)
            let consumer = historyConsumer
            do {
                libraryWorkspace = try await LibraryWorkspace.make(
                    controller: store, draftDirectory: directory.appendingPathComponent("Drafts"),
                    searchService: searchService, pasteService: pasteService,
                    refreshSearch: { try await consumer?.synchronize() },
                    collectionsUpdate: collectionsUpdate
                )
                libraryWorkspace?.onCollectionsChanged = { [weak self] in self?.onCollectionsChanged?() }
                libraryInitializationError = nil
            } catch {
                libraryInitializationError = "The editor could not be opened. Your saved content is preserved."
            }
            let lifecycleDefaults = library.preferencesSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
            let maintenance = LibraryMaintenance(
                controller: store, identity: storeIdentity, directory: directory,
                preferences: LifecyclePreferences(defaults: lifecycleDefaults),
                didChange: { [weak self] in await self?.refresh() }
            )
            self.maintenance = maintenance
            isReady = true
            message = nil
            await refresh()
            maintenance.start()
            monitor?.start()
            onServicesChanged?()
        } catch {
            message = "The local library could not be opened."
        }
    }

    /// A search index failure leaves capture and the library usable; searches
    /// then report the index as unavailable.
    private func startSearch(store: PersistenceController, directory: URL) async {
        let status = SearchIndexStatus()
        searchStatus = status
        let searchDirectory = directory.appendingPathComponent("Search", isDirectory: true)
        guard let index = try? await Task.detached(priority: .utility, operation: {
            try SQLiteSearchIndex(directory: searchDirectory)
        }).value else {
            status.update(.unavailable)
            searchService = SearchService(index: nil, status: status)
            return
        }
        let consumer = HistoryConsumer(controller: store, index: index, status: status)
        searchIndex = index
        historyConsumer = consumer
        searchService = SearchService(index: index, status: status)
        await consumer.start()
    }

    /// Catches up a search index that a local save marked behind. A ready index needs no pass.
    func synchronizeSearch() async throws {
        guard let state = searchStatus?.state, state == .updating || state == .rebuilding else { return }
        try await historyConsumer?.synchronize()
    }

    /// Keep primary stores and drafts intact. Search remains unavailable until
    /// restart rebuilds it, so a full disk cannot cause a rebuild/eviction loop.
    /// The monitor asks as the disk fills, not for each copy that finds it
    /// still full.
    private func recoverFromDiskPressure() async {
        guard let index = searchIndex else { return }
        let consumer = historyConsumer
        searchStatus?.suspend()
        await consumer?.stopAndDrain()
        guard searchIndex === index else { return }
        historyConsumer = nil
        do {
            try await Task.detached(priority: .utility) { try index.evictForDiskPressure() }.value
            guard searchIndex === index else { return }
            actionMessage = "Search cache cleared. Your content and drafts are preserved. Restart after freeing space to rebuild search."
        } catch {
            guard searchIndex === index else { return }
            actionMessage = "Your content and drafts are preserved; the search cache could not be cleared."
        }
    }

    /// A copy was kept. The recent clips are read again, and a link's page is loaded for its preview. Text copied, a
    /// clip copied again as much as a new one, is translated in the background where Translate automatically is on,
    /// as an image's text is recognized where Extract text automatically is. A clip the recent clips don't list yet,
    /// as when another read of them overtook this one, is tried for both: an image or a file has no text of its own
    /// to translate, and a text no image to read, which fails unsaid.
    private func captured(_ result: CaptureResult) async {
        await refresh()
        let kind = recent.first(where: { $0.history == result.ref })?.kind
        if kind == .url { await requestLinkPreview(of: result.ref) }
        // An image copied, again as much as new, is read in the background where Extract text automatically is on.
        if let keepsLineBreaks = automaticExtraction?(), kind == nil || kind == .image {
            derivedText?.extractAutomatically(result.ref, keepingLineBreaks: keepsLineBreaks)
        }
        guard let languages = automaticTranslation?(), kind == nil || kind == .text else { return }
        derivedText?.translateAutomatically(result.ref, fixed: languages.fixed, lastUsed: languages.lastUsed)
    }

    private func enqueueCaptured(_ result: CaptureResult, observationGeneration: UInt64?) async {
        guard let observationGeneration, let pasteQueue,
              pasteQueue.acceptsCapture(observationGeneration: observationGeneration) else { return }
        _ = enqueueCaptured(result, source: .captured(observationGeneration: observationGeneration))
    }

    private func enqueueCaptured(_ result: CaptureResult, source: PasteQueueEntrySource) -> Bool {
        guard let pasteQueue, pasteQueue.isWindowVisible(), let item = recent.first(where: { $0.history == result.ref }) else { return false }
        pasteQueue.enqueue(PasteQueueEntry(storeIdentity: pasteQueue.storeIdentity, ref: result.ref,
                                           expectedKind: item.kind, displayTitle: item.memoTitle ?? item.title,
                                           displaySubtitle: item.memoTitle == nil ? nil : item.title, source: source))
        return true
    }

    var queueCopyTarget: PasteTarget? { directPaste.frontmostTarget() }
    var hasPendingQueueCopyRequests: Bool { monitor?.hasPendingQueueCopyRequests == true }

    func copySelectionToQueue(from pressedTarget: PasteTarget?, while isCurrentSource: @escaping () -> Bool = { true },
                              completion: @escaping (String) -> Void) {
        let unavailable = WorkflowText.value("No new selection was added to the queue.", "未将新选区加入队列。")
        guard isCurrentSource(), isReady, let monitor, let queue = pasteQueue, queue.isWindowVisible(),
              let target = pressedTarget, queueCopyTarget == target,
              let source = target.bundleIdentifier, queueCopyAllowedTarget == nil || queueCopyAllowedTarget == source,
              !directPaste.isSecureInputEnabled() else {
            completion(unavailable)
            return
        }
        guard directPaste.canPostEvents() else {
            completion(WorkflowText.value("Allow Direct Paste in Keeptide Settings to copy a selection.",
                                          "请在 Keeptide 设置中启用直接粘贴，以复制外部选区。"))
            return
        }
        let generation = queue.requestGeneration
        let requested = monitor.requestQueueCopy(source: source, isCurrent: { [weak self, weak queue] in
            guard let self, let queue, pasteQueue === queue, queue.acceptsRequest(generation: generation), isCurrentSource()
            else { return false }
            return directPaste.frontmostTarget() == target && directPaste.canPostEvents() && !directPaste.isSecureInputEnabled()
        }, send: { [weak self] in self?.directPaste.copySelection(target.processIdentifier) == true }) {
            [weak self, weak queue] result in
            guard let self, let queue, pasteQueue === queue, queue.acceptsRequest(generation: generation) else { return }
            let added = result.map { enqueueCaptured($0, source: .manual) } ?? false
            completion(added ? WorkflowText.value("Added to Paste Queue", "已加入粘贴队列") : unavailable)
        }
        if !requested { completion(unavailable) }
    }

    /// A copied link's page is loaded for its preview at once, where loading previews is on, so that its card has it
    /// when quick access opens.
    private func requestLinkPreview(of ref: ContentRef) async {
        guard let linkPreviews, linkPreviews.loadsPreviews, let previewService,
              let link = try? await previewService.detail(for: ref, kind: .url, frameSize: .zero).wholeLink
        else { return }
        linkPreviews.request(link)
    }

    /// Stops what Extract text automatically started, as it is turned off.
    func stopAutomaticExtraction() {
        derivedText?.stopAutomaticExtraction()
    }

    func refresh() async {
        guard let controller else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        do {
            let rows = try await ContentRepository(controller: controller).recent(limit: 200)
            guard generation == refreshGeneration else { return }
            recent = rows.filter { $0.history != nil }
            await libraryWorkspace?.reload()
            actionMessage = nil
            onRecentClipsChanged?()
        } catch {
            actionMessage = "Recent clips could not be loaded."
        }
    }

    /// Settings' Clear Saved Results…: removes every result of text recognition and translation the library open now
    /// keeps, and has what showed them forget them; nothing under way stops. Returns how many went.
    func clearSavedResults() async throws -> Int {
        guard let derivedTextStore else { throw CancellationError() }
        let removed = try await derivedTextStore.removeAll()
        derivedText?.forgetSavedResults()
        onSavedResultsCleared?()
        // The library's rows say what search keeps of each item, recognized text included: brought up to date first.
        await libraryWorkspace?.reload()
        // The library's images without text are counted again, unless a run is reading them.
        if existingImages?.phase == .idle { await existingImages?.recount() }
        return removed
    }

    func shutdown() async {
        // Revoke every queue-bound paste session before the first suspension point. A delayed validation, content
        // read, or template submission must not write to the pasteboard while the rest of shutdown drains services.
        templateUseCoordinator?.cancel()
        pasteQueue?.stopAndClear()
        pasteQueueCoordinator = nil
        templateUseCoordinator = nil
        pasteQueue = nil
        // A run reading the library's images ends first, so that nothing more is read as the services close.
        existingImages?.close()
        existingImages = nil
        savedResults = nil
        derivedTextStore = nil
        // Export owns a pinned snapshot and a security-scoped destination. Drain it before any store service closes.
        await exportCoordinator?.stopAndDrain()
        exportCoordinator = nil
        await maintenance?.stopAndDrain()
        maintenance = nil
        // Recognition stops, and the results being saved are written, before the store closes.
        await derivedText?.stopAndDrain()
        derivedText = nil
        requestEngines = nil
        // A run left part way resumes at the next launch.
        collectionsUpdate?.cancel()
        await collectionsUpdate?.value
        collectionsUpdate = nil
        if let foregroundObserver { NSWorkspace.shared.notificationCenter.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        await monitor?.stopAndDrain()
        monitor = nil
        await historyConsumer?.stopAndDrain()
        historyConsumer = nil
        // Stop publishing generation-bound local authorization before the store closes.
        previewService = nil
        fileAccessStore = nil
        fileAccessIdentity = nil
        try? await controller?.close()
        controller = nil
        searchIndex?.close()
        searchIndex = nil
        #if DEBUG
        // Only once its store and search index are closed.
        manualPasteQASession?.remove()
        manualPasteQASession = nil
        #endif
        searchService = nil
        searchStatus = nil
        libraryWorkspace = nil
        pasteService = nil
        usageStore = nil
        isReady = false
        onServicesChanged?()
    }
}

/// The library a capture session opens: the user's own, a UI test session's, or in a Debug build the manual paste QA
/// session's. Choosing one opens nothing.
enum CaptureLibrary {
    case user(directory: URL)
    case test(CaptureTestConfiguration)
    #if DEBUG
    case manualPasteQA(ManualPasteQASession)
    #endif

    /// A test session wins over the manual paste QA session, which is chosen only when asked for. `userLibrary` is
    /// looked up only when neither is chosen. A Release build has no QA session: asked for one, it chooses nothing
    /// (nil), so nothing opens; it never falls back to the user's library. Nor does a test process ever choose the
    /// user's library, which records the general clipboard: where XCTest runs, as in the app that hosts the unit
    /// tests, it chooses nothing. A test of the choice itself says it is not one with `isRunningTests`.
    static func choose(testSessionID: UUID?, manualPasteQA: Bool,
                       isRunningTests: Bool = LaunchConfiguration.isRunningTests(ProcessInfo.processInfo.environment),
                       userLibrary: @autoclosure () throws -> URL) rethrows -> CaptureLibrary? {
        if let testSessionID { return .test(CaptureTestConfiguration(id: testSessionID)) }
        if manualPasteQA {
            #if DEBUG
            return .manualPasteQA(ManualPasteQASession(id: UUID()))
            #else
            return nil
            #endif
        }
        guard !isRunningTests else { return nil }
        return .user(directory: try userLibrary())
    }

    /// Application Support/Keeptide/Library. Looking it up creates Application Support when it is missing.
    static func userLibraryDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                                    create: true).appendingPathComponent("Keeptide/Library")
    }

    var directory: URL {
        switch self {
        case .user(let directory): return directory
        case .test(let configuration): return configuration.directory
        #if DEBUG
        case .manualPasteQA(let session): return session.directory
        #endif
        }
    }

    /// nil is the standard defaults, the user's own.
    var preferencesSuite: String? {
        switch self {
        case .user: return nil
        case .test(let configuration): return configuration.preferencesSuite
        #if DEBUG
        case .manualPasteQA(let session): return session.preferencesSuite
        #endif
        }
    }

    /// The manual paste QA session never records the clipboard.
    var recordsClipboard: Bool {
        #if DEBUG
        if case .manualPasteQA = self { return false }
        #endif
        return true
    }

    /// The one app that direct paste may reach, if any. A test session pastes only into the system test host: any
    /// other app would paste from the general clipboard, not from the session's.
    var directPasteOnlyTo: String? {
        if case .test = self { return CaptureTestConfiguration.systemTestHostBundleIdentifier }
        return nil
    }
}
