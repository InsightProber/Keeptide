import AppKit

@MainActor
final class AppEnvironment {
    let captureSession: CaptureSession
    let quickAccessPreferences: QuickAccessPreferences
    let shortcutCoordinator: GlobalShortcutCoordinator
    let queueCopyShortcut: GlobalShortcutCoordinator?
    private let queueCopyToast = CopyToastController(duration: .seconds(2))
    let launchAtLogin: any LaunchAtLoginControlling
    let onboardingPreferences: OnboardingPreferences
    /// Each provider's key and the models it lists, kept once for the whole app, for Settings and for what a person
    /// is asked before a request goes to a cloud model.
    let cloudConnections: ProviderConnections
    /// What a person chose for cloud models: each task's engine, the models, the answers about sending.
    let cloudChoices: CloudModelPreferences
    private(set) var ephemeralPreferencesSuiteName: String?
    private let makePanel: () -> PanelController
    private let makeLibrary: () -> LibraryWindowController
    private let settingsFactory: (() -> SettingsWindowController)?
    private let onboardingFactory: ((OnboardingActions) -> OnboardingWindowController)?
    private let showLibraryOverride: (() -> Void)?
    private var panel: PanelController?
    private var library: LibraryWindowController?
    private var settingsWindow: SettingsWindowController?
    private var onboardingWindow: OnboardingWindowController?
    private var pasteQueueShortcut: PasteQueueShortcut?
    private var pasteQueueWindow: PasteQueuePanelController?
    private var promptTemplateWindow: PromptTemplateWindowController?
    private var emptyQueueAutoClose: (queueID: ObjectIdentifier, generation: UInt64)?
    /// Shows the Enable Direct Paste alert and returns the button chosen. Tests replace it, since a real alert waits.
    var runDirectPasteAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    /// Brings Keeptide to the front for the Enable Direct Paste alert. Tests replace it, so that they never bring the
    /// test host forward.
    var activateApp: () -> Void = { NSApplication.shared.activate() }

    init(captureSession: CaptureSession? = nil,
         quickAccessPreferences: QuickAccessPreferences? = nil,
         shortcutCoordinator: GlobalShortcutCoordinator? = nil,
         queueCopyShortcut: GlobalShortcutCoordinator? = nil,
         launchAtLogin: (any LaunchAtLoginControlling)? = nil,
         onboardingPreferences: OnboardingPreferences? = nil,
         linkPreviews: LinkPreviewCenter? = nil,
         cloudConnections: ProviderConnections? = nil,
         cloudChoices: CloudModelPreferences? = nil,
         makePanel: (() -> PanelController)? = nil,
         makeLibrary: (() -> LibraryWindowController)? = nil,
         makeSettings: (() -> SettingsWindowController)? = nil,
         makeOnboarding: ((OnboardingActions) -> OnboardingWindowController)? = nil,
         showLibrary: (() -> Void)? = nil) {
        let needsEphemeralDefaults = captureSession == nil || quickAccessPreferences == nil
            || shortcutCoordinator == nil || onboardingPreferences == nil || cloudConnections == nil
            || cloudChoices == nil
        let ephemeralSuiteName = needsEphemeralDefaults
            ? "Keeptide.AppEnvironment.\(UUID().uuidString)" : nil
        let ephemeralDefaults = ephemeralSuiteName.flatMap(UserDefaults.init(suiteName:))
        let captureSession = captureSession ?? CaptureSession(
            preferences: CapturePreferences(defaults: ephemeralDefaults!)
        )
        let quickAccessPreferences = quickAccessPreferences ?? QuickAccessPreferences(defaults: ephemeralDefaults!)
        captureSession.preservePreferenceIdentity()
        self.captureSession = captureSession
        self.quickAccessPreferences = quickAccessPreferences
        self.shortcutCoordinator = shortcutCoordinator ?? GlobalShortcutCoordinator(
            preferences: GlobalShortcutPreferences(defaults: ephemeralDefaults!),
            shouldInstallHandler: false
        )
        self.launchAtLogin = launchAtLogin ?? LaunchAtLoginModel(service: InertLaunchAtLoginService())
        self.onboardingPreferences = onboardingPreferences
            ?? OnboardingPreferences(defaults: ephemeralDefaults!)
        // Made for a test, the cloud models keep keys in memory and reach no provider.
        let cloudConnections = cloudConnections
            ?? ProviderConnections(defaults: ephemeralDefaults!, services: .inMemory(syntheticProviders: false))
        let cloudChoices = cloudChoices ?? CloudModelPreferences(defaults: ephemeralDefaults!)
        self.cloudConnections = cloudConnections
        self.cloudChoices = cloudChoices
        // What a person is asked before a request goes to a cloud model, in every library the session opens from now
        // on: a session made here opens none before this.
        captureSession.sendConsent = SendConsent(preferences: cloudChoices, connections: cloudConnections)
        ephemeralPreferencesSuiteName = ephemeralSuiteName
        self.makePanel = makePanel ?? { [weak captureSession] in
            // The panel reads the same preferences the Settings window edits.
            PanelController(state: QuickAccessState(services: { captureSession?.quickAccessServices }),
                            preferences: quickAccessPreferences)
        }
        self.makeLibrary = makeLibrary ?? {
            LibraryWindowController(
                session: captureSession,
                preferences: quickAccessPreferences,
                autosaveName: ProcessInfo.processInfo.arguments.contains("--ui-testing")
                    ? nil : "KeeptideLibraryWindow"
            )
        }
        self.queueCopyShortcut = queueCopyShortcut
        settingsFactory = makeSettings
        onboardingFactory = makeOnboarding
        showLibraryOverride = showLibrary
        var pressedCopy: (source: QueueCopySource, queue: PasteQueueSession, generation: UInt64)?
        queueCopyShortcut?.onCopyKeyDown = { [weak self] in
            guard let self, let queue = captureSession.pasteQueue, let source = queueCopySource else {
                pressedCopy = nil
                return
            }
            pressedCopy = (source, queue, queue.requestGeneration)
        }
        queueCopyShortcut?.onInvoke = { [weak self] in
            defer { pressedCopy = nil }
            guard let self, let (source, queue, generation) = pressedCopy, captureSession.pasteQueue === queue,
                  queue.requestGeneration == generation, queueCopySource == source else { return }
            copyToQueue(source, queue: queue)
        }
        // New text is translated in the background where Translate automatically is on, into the language quick access
        // would translate it into.
        captureSession.automaticTranslation = { [weak self] in
            guard let preferences = self?.quickAccessPreferences, preferences.translatesAutomatically else { return nil }
            return (preferences.fixedTranslationTarget, preferences.translationTarget)
        }
        // Copied links have their pages' previews loaded where Load link previews is on; turned off, the previews kept
        // go.
        captureSession.linkPreviews = linkPreviews
        if let linkPreviews, !quickAccessPreferences.loadsLinkPreviews {
            // Turned off in an earlier run that ended before it removed them.
            Task { await linkPreviews.clear() }
        }
        quickAccessPreferences.onLoadsLinkPreviewsChange = { [weak linkPreviews] loads in
            guard !loads, let linkPreviews else { return }
            Task { await linkPreviews.clear() }
        }
        // New images are read in the background where Extract text automatically is on, in the layout Settings gives,
        // and what it started stops as it is turned off.
        captureSession.automaticExtraction = { [weak self] in
            guard let preferences = self?.quickAccessPreferences, preferences.extractsTextAutomatically else { return nil }
            return preferences.keepsLineBreaks
        }
        quickAccessPreferences.automaticExtractionTurnedOff = { [weak captureSession] in
            captureSession?.stopAutomaticExtraction()
        }
        // Recognize Existing Images… reads in the layout Settings gives as each image is read.
        captureSession.keepsLineBreaks = { [weak self] in self?.quickAccessPreferences.keepsLineBreaks ?? true }
        // Quick access reads again what its cards and column show of saved results, once Settings cleared them.
        captureSession.onSavedResultsCleared = { [weak self] in self?.panel?.state.savedResultsCleared() }
        captureSession.onServicesChanged = { [weak self] in
            guard let self else { return }
            self.pasteQueueShortcut?.reconnect()
            self.pasteQueueWindow?.close()
            self.pasteQueueWindow = nil
            self.promptTemplateWindow?.close()
            self.promptTemplateWindow = nil
            self.panel?.state.servicesDidChange()
            let lifecycle = self.captureSession.maintenance?.settings
            self.settingsModel.updateLifecycle(lifecycle)
            self.settingsModel.updateExistingImages(self.captureSession.existingImages)
            self.settingsModel.updateSavedResults(self.captureSession.savedResults)
            self.settingsWindow?.updateLifecycle(lifecycle)
            // What direct paste needs is known once the library opens: the welcome, shown before, says it then.
            self.settingsModel.directPaste.refresh()
        }
        captureSession.onTemplateUseRequested = { [weak self] coordinator in
            self?.showPromptTemplate(coordinator)
        }
    }

    isolated deinit {
        if let ephemeralPreferencesSuiteName {
            UserDefaults(suiteName: ephemeralPreferencesSuiteName)?
                .removePersistentDomain(forName: ephemeralPreferencesSuiteName)
        }
    }

    lazy private(set) var settingsModel = SettingsModel(
        quickAccess: quickAccessPreferences,
        capture: captureSession.preferences,
        lifecycle: captureSession.maintenance?.settings,
        shortcut: shortcutCoordinator,
        queueCopyShortcut: queueCopyShortcut,
        launchAtLogin: launchAtLogin,
        directPaste: DirectPasteSettingsModel(
            setup: captureSession.directPasteSetup,
            read: { [weak self] in self?.directPasteAccessState() },
            turnOn: { [weak self] in self?.showEnableDirectPaste() }
        ),
        existingImages: captureSession.existingImages,
        savedResults: captureSession.savedResults,
        cloudModels: CloudModelsSettings(connections: cloudConnections, choices: cloudChoices),
        actions: SettingsActions(
            showWelcome: { [weak self] in self?.showOnboarding() },
            exportArchive: { [weak self] in self?.exportLibrary() }
        ),
        canExport: { [weak self] in self?.canExportLibrary ?? false }
    )

    /// Done, and closing the welcome, only complete it; Open Library completes it and opens the Library.
    var onboardingActions: OnboardingActions {
        OnboardingActions(
            done: { [weak self] in self?.onboardingPreferences.completeCurrentVersion() },
            openLibrary: { [weak self] in
                guard let self else { return }
                self.onboardingPreferences.completeCurrentVersion()
                self.showLibrary()
            }
        )
    }

    var panelController: PanelController {
        if let panel { return panel }
        let panel = makePanel()
        self.panel = panel
        captureSession.onRecentClipsChanged = { [weak panel] in panel?.state.recentClipsChanged() }
        captureSession.onCollectionsChanged = { [weak panel] in panel?.state.collectionsDidChange() }
        // The panel's ⋯ menu does what the menu bar's Open Library and Settings… do.
        panel.onOpenLibrary = { [weak self] in self?.showLibrary() }
        // Show in Library opens the list the clip or its snippet is in, with it selected; New Snippet starts one in the
        // collection the panel lists, or in Unfiled under All Snippets.
        panel.onOpenInLibrary = { [weak self] ref, showsSnippet in
            self?.showLibrary()
            self?.libraryWindowController.open(ref, showsSnippet: showsSnippet)
        }
        panel.onOpenInLibraryForNaming = { [weak self] ref, showsSnippet in
            self?.showLibrary()
            self?.libraryWindowController.open(ref, showsSnippet: showsSnippet, focusTitle: true)
        }
        panel.onNewSnippet = { [weak self] collection in
            self?.showLibrary()
            self?.libraryWindowController.newSnippet(in: collection.map { .collection($0) } ?? .allSnippets)
        }
        panel.onOpenSettings = { [weak self] in self?.showSettings() }
        panel.onOpenAISettings = { [weak self] in self?.showSettings(tab: .ai) }
        panel.onOpenAccountPage = { NSWorkspace.shared.open($0) }
        panel.onEnableDirectPaste = { [weak self] in self?.showEnableDirectPaste() }
        panel.onShowPasteQueue = { [weak self] in self?.showPasteQueue() }
        panel.onShowPromptTemplate = { [weak self] in self?.showPromptTemplate($0) }
        // The toolbar says why new copies are not kept, while that is so.
        panel.captureNotice = { [weak self] in self?.captureSession.captureNotice }
        return panel
    }

    var libraryWindowController: LibraryWindowController {
        if let library { return library }
        let library = makeLibrary()
        self.library = library
        library.shouldRestoreAccessory = { [weak self, weak library] in
            self?.shouldRestoreAccessory(excluding: library?.window) ?? true
        }
        return library
    }

    var settingsWindowController: SettingsWindowController {
        if let settingsWindow { return settingsWindow }
        let settingsWindow = settingsFactory?() ?? SettingsWindowController(
            model: settingsModel
        )
        self.settingsWindow = settingsWindow
        settingsWindow.shouldRestoreAccessory = { [weak self, weak settingsWindow] in
            self?.shouldRestoreAccessory(excluding: settingsWindow?.window) ?? true
        }
        return settingsWindow
    }

    var libraryIsRecentlyDeleted: Bool {
        library?.commands.isRecentlyDeleted == true
    }

    var onboardingWindowController: OnboardingWindowController {
        if let onboardingWindow { return onboardingWindow }
        let actions = onboardingActions
        let onboardingWindow = onboardingFactory?(actions) ?? OnboardingWindowController(
            actions: actions, directPaste: settingsModel.directPaste
        )
        self.onboardingWindow = onboardingWindow
        onboardingWindow.shouldRestoreAccessory = { [weak self, weak onboardingWindow] in
            self?.shouldRestoreAccessory(excluding: onboardingWindow?.window) ?? true
        }
        return onboardingWindow
    }

    func showLibrary() {
        panel?.close()
        if let showLibraryOverride {
            showLibraryOverride()
            return
        }
        libraryWindowController.show()
    }

    /// Shows Settings, on `tab` where one is given.
    func showSettings(tab: SettingsTab? = nil) {
        if let tab { settingsModel.selectedTab = tab }
        panel?.close()
        launchAtLogin.refresh()
        // Do not infer permission from opening System Settings. macOS only exposes the new
        // decision after Keeptide becomes active again; applicationDidBecomeActive refreshes it.
        let lifecycle = captureSession.maintenance?.settings
        settingsModel.updateLifecycle(lifecycle)
        settingsWindowController.updateLifecycle(lifecycle)
        settingsWindowController.show()
    }

    func beginQueueShortcutTrial(onBindingStatusChange: ((PasteQueueShortcut.BindingStatus) -> Void)? = nil) {
        let shortcut = PasteQueueShortcut(session: captureSession)
        shortcut.onBindingStatusChange = onBindingStatusChange
        pasteQueueShortcut = shortcut
    }

    var queueShortcutBindingStatus: PasteQueueShortcut.BindingStatus? { pasteQueueShortcut?.bindingStatus }

    private enum QueueCopySource: Equatable {
        case card(QuickAccessState.CopyTarget)
        case external(PasteTarget)
    }

    /// Nonactivating windows can have keyboard focus while macOS still calls the previous app frontmost.
    private var queueCopySource: QueueCopySource? {
        if let panel {
            if panel.isSessionOpen {
                guard let window = panel.window, window.isVisible, !panel.isHiddenForPaste, window.attachedSheet == nil,
                      panel.state.commandReview == nil, panel.state.resultColumn == nil else { return nil }
                if let keyWindow = NSApp.keyWindow, keyWindow.isVisible, keyWindow !== window { return nil }
                return panel.state.copyTarget.map(QueueCopySource.card)
            }
            // A visible Quick Access window is never permission to copy from the application behind it. This also
            // fails closed during AppKit's brief show/close transitions, when window visibility and session state can
            // be observed on adjacent event-loop turns.
            if panel.window?.isVisible == true { return nil }
        }
        guard !NSApp.isActive, NSApp.keyWindow?.isVisible != true else { return nil }
        return captureSession.queueCopyTarget.map(QueueCopySource.external)
    }

    private func copyToQueue(_ source: QueueCopySource, queue: PasteQueueSession) {
        let opening = pasteQueueWindow?.window?.isVisible != true
        let generation = queue.requestGeneration
        showPasteQueue()
        let closeIfStillEmpty = { [weak self] in
            guard opening, let self, captureSession.pasteQueue === queue,
                  queue.acceptsRequest(generation: generation), queue.entries.isEmpty else { return }
            pasteQueueWindow?.close()
        }
        switch source {
        case .card(let target):
            Task { [weak self] in
                if self?.queueCopySource == source {
                    await self?.panel?.state.enqueueSelection(target, requestGeneration: generation)
                }
                closeIfStillEmpty()
            }
        case .external(let target):
            if opening {
                emptyQueueAutoClose = (ObjectIdentifier(queue), generation)
            }
            captureSession.copySelectionToQueue(from: target, while: { [weak self] in self?.queueCopySource == source }) {
                [weak self] message in
                guard let self else { return }
                if !self.captureSession.hasPendingQueueCopyRequests,
                   let autoClose = self.emptyQueueAutoClose,
                   autoClose.queueID == ObjectIdentifier(queue), autoClose.generation == generation {
                    self.emptyQueueAutoClose = nil
                    if self.captureSession.pasteQueue === queue,
                       queue.acceptsRequest(generation: generation), queue.entries.isEmpty {
                        self.pasteQueueWindow?.close()
                    }
                }
                if let screen = NSScreen.main { self.queueCopyToast.show(message, centeredOn: screen.visibleFrame) }
            }
        }
    }

    func showPasteQueue() {
        guard let coordinator = captureSession.pasteQueueCoordinator else { return }
        let opening = !coordinator.queue.isWindowVisible()
        if pasteQueueWindow == nil {
            pasteQueueWindow = PasteQueuePanelController(coordinator: coordinator, onAdd: { [weak self] in
                self?.panelController.show()
            })
        }
        pasteQueueWindow?.show()
        if opening, !coordinator.queue.isCollecting { coordinator.queue.startCollecting() }
    }

    private func showPromptTemplate(_ coordinator: TemplateUseCoordinator) {
        let window = promptTemplateWindow ?? PromptTemplateWindowController()
        promptTemplateWindow = window
        let queueWindow = coordinator.formPresentation == .queueCompact ? pasteQueueWindow?.window : nil
        window.show(coordinator, adjacentTo: queueWindow)
    }

    var canExportLibrary: Bool {
        captureSession.isReady && captureSession.exportCoordinator?.canStart == true && !libraryIsRecentlyDeleted
    }

    func exportLibrary() {
        guard canExportLibrary else { return }
        showLibrary()
        libraryWindowController.exportLibrary(nil)
    }

    func showOnboarding() {
        panel?.close()
        onboardingWindowController.show()
    }

    func showOnboardingIfNeeded(force: Bool = false) -> Bool {
        guard force || onboardingPreferences.snapshot().needsCurrentOnboarding else { return false }
        showOnboarding()
        return true
    }

    func applicationDidBecomeActive() {
        launchAtLogin.refresh()
        // Coming back from System Settings, Settings shows what was changed there.
        settingsModel.directPaste.refresh()
        settingsWindow?.refreshIfOpen()
    }

    /// Whether Keeptide can paste directly, read through the panel's paste service, the capture session's own; nil
    /// without a library.
    func directPasteAccessState() -> DirectPasteAccessState? {
        if let panel { return panel.state.directPasteAccessState() }
        return captureSession.pasteService?.accessState()
    }

    /// Enable Direct Paste… from the panel, Settings or Welcome. The alert explains this macOS's setup before asking.
    /// Opening System Settings is not evidence that permission changed, so the current state is not refreshed here.
    func showEnableDirectPaste() {
        panel?.close()
        activateApp()
        // The paste service that asks is the panel's, as for the state; both have the same system.
        let setup = panel?.state.directPasteSetup ?? captureSession.directPasteSetup
        let alert = Self.enableDirectPasteAlert(setup: setup)
        guard runDirectPasteAlert(alert) == .alertFirstButtonReturn else { return }
        if let panel {
            panel.state.requestDirectPasteAccess()
        } else {
            captureSession.pasteService?.requestDirectPasteAccess()
        }
        // Do not refresh here: opening System Settings is not evidence that permission changed.
    }

    /// What Enable Direct Paste… shows before anything is asked of the system: this macOS's steps and why access is
    /// needed. The request itself never changes the displayed state.
    static func enableDirectPasteAlert(setup: DirectPasteSetup) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Turn On Direct Paste"
        let steps = setup.steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        alert.informativeText = [
            "Keeptide pastes by pressing ⌘V in the app you were using. Click Open System Settings, then:\n\n" + steps,
            setup.reassurance,
            "Keeptide stays in copy mode until macOS verifies the permission."
        ].joined(separator: "\n\n")
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    private func shouldRestoreAccessory(excluding closingWindow: NSWindow?) -> Bool {
        let regularWindows = [library?.window, settingsWindow?.window, onboardingWindow?.window]
        return !regularWindows.compactMap { $0 }.contains { $0 !== closingWindow && $0.isVisible }
    }
}

@MainActor
final class InertLaunchAtLoginService: LaunchAtLoginServicing {
    let status: LaunchAtLoginServiceStatus = .unavailable
    func register() async throws {}
    func unregister() async throws {}
}

extension CaptureSession {
    /// What the quick access panel reads and acts through while the library is open; nil while it is not. The frequent
    /// wing reads the same usage store that the session's copies and pastes record their uses in.
    var quickAccessServices: QuickAccessServices? {
        guard let contentRepository, let pasteService else { return nil }
        // Each request's engine is made as it is asked for, and With menus offer the engines as they are then.
        var requestEngine: (@MainActor (DerivedTextOperation) -> Result<(any ChosenEngine)?, GenerationError>)?
        var engineChoices: (@MainActor (DerivedTextOperation) -> [RequestEngineOption])?
        var offersEngineChoice: (@MainActor (DerivedTextOperation) -> Bool)?
        var providerEngine: (@MainActor (DerivedTextOperation, ProviderPreset.ID)
            -> Result<any ChosenEngine, GenerationError>)?
        if let engines = requestEngines {
            requestEngine = { operation in engines.engine(for: operation).map { $0 } }
            engineChoices = { operation in engines.choices(for: operation) }
            offersEngineChoice = { operation in engines.offersChoice(for: operation) }
            providerEngine = { operation, provider in engines.engine(for: operation, from: provider).map { $0 } }
        }
        return QuickAccessServices(
            repository: contentRepository,
            search: searchService,
            paste: pasteService,
            pasteQueue: pasteQueue,
            preview: previewService,
            usage: usageStore,
            library: libraryService,
            fileAccess: fileAccessStore,
            fileAccessIdentity: fileAccessIdentity,
            collections: collectionService,
            collectionChanges: collectionService,
            lifecycle: maintenance,
            derivedText: derivedText,
            linkPreviews: linkPreviews,
            synchronizeSearch: { [weak self] in
                guard let self else { return }
                try await self.synchronizeSearch()
            },
            requestEngine: requestEngine,
            engineChoices: engineChoices,
            offersEngineChoice: offersEngineChoice,
            providerEngine: providerEngine
        )
    }

    /// What the Library's result column reads and acts through while the library is open; nil while it is not. Its
    /// requests go to the same engines quick access's do, made as they are asked for. `preferences` are quick
    /// access's, which Settings edits: recognized text is laid out, and translations made in the languages, they say.
    func libraryResultColumnServices(preferences: QuickAccessPreferences?,
                                     announce: @escaping @MainActor (String) -> Void) -> LibraryResultColumn.Services? {
        guard let derivedText, let paste = pasteService, let library = libraryService else { return nil }
        var services = LibraryResultColumn.Services(
            derivedText: derivedText,
            copyText: { paste.copyText($0) },
            saveSnippet: { [weak self] text in
                let identity = try await library.controller.identity()
                _ = try await library.create(MemoDraft(body: text), expecting: identity)
                // The lists and their counts show the new snippet.
                await self?.libraryWorkspace?.reload()
            },
            keepsLineBreaks: { preferences?.keepsLineBreaks ?? true },
            announce: announce,
            translationTargets: { (preferences?.fixedTranslationTarget, preferences?.translationTarget) },
            keepLastUsed: { preferences?.translationTarget = $0 },
            openAISettings: { NSApp.sendAction(#selector(AppDelegate.showAISettings(_:)), to: nil, from: nil) },
            openAccountPage: { NSWorkspace.shared.open($0) }
        )
        if let engines = requestEngines {
            services.requestEngine = { operation in engines.engine(for: operation).map { $0 } }
            services.providerEngine = { operation, provider in
                engines.engine(for: operation, from: provider).map { $0 }
            }
            services.engineChoices = { operation in engines.choices(for: operation) }
            services.offersEngineChoice = { operation in engines.offersChoice(for: operation) }
        }
        return services
    }
}
