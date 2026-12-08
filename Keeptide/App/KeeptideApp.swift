import AppKit
import Carbon

@main
enum KeeptideApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Made when the app finishes launching; a test gives a delegate its own.
    var environment: AppEnvironment?
    private var menuBarController: MenuBarController?
    private var initializationTask: Task<Void, Never>?
    private var ephemeralPreferencesSuiteName: String?
    private var isShuttingDown = false
    #if DEBUG
    /// Once the isolated A/C queue was created, it remains prepared even as real pastes consume its entries.
    private var physicalQueueQAPrepared: Bool?
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.mainMenu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")

        let processInfo = ProcessInfo.processInfo
        let launchConfiguration = LaunchConfiguration(
            arguments: processInfo.arguments,
            environment: processInfo.environment
        )
        #if DEBUG
        let manualPasteQASession = launchConfiguration.shouldStartManualPasteQA
            ? ManualPasteQASession(id: UUID()) : nil
        #endif
        let preferencesDefaults: UserDefaults = {
            if let testSessionID = launchConfiguration.captureTestSessionID {
                return UserDefaults(suiteName: CaptureTestConfiguration(id: testSessionID).preferencesSuite)!
            }
            #if DEBUG
            if let manualPasteQASession {
                return UserDefaults(suiteName: manualPasteQASession.preferencesSuite)!
            }
            #endif
            if launchConfiguration.shouldUseEphemeralApplicationState {
                let suiteName = "Keeptide.Launch.\(UUID().uuidString)"
                ephemeralPreferencesSuiteName = suiteName
                return UserDefaults(suiteName: suiteName)!
            }
            return .standard
        }()
        let (onboardingPreferences, capturePreferences) = Self.launchPreferences(in: preferencesDefaults)
        // The one place that wires direct paste to the system. A test session pastes only into the system test host.
        let captureSession = CaptureSession(preferences: capturePreferences, directPaste: .live)
        let shortcutCoordinator = GlobalShortcutCoordinator(
            preferences: GlobalShortcutPreferences(defaults: preferencesDefaults),
            shouldInstallHandler: launchConfiguration.shouldRegisterGlobalHotKey,
            registration: Self.shortcutRegistration(for: launchConfiguration)
        )
        let queueCopyShortcut = GlobalShortcutCoordinator(
            preferences: GlobalShortcutPreferences(defaults: preferencesDefaults, key: GlobalShortcutPreferences.queueCopyKey),
            shouldInstallHandler: launchConfiguration.shouldRegisterGlobalHotKey && !launchConfiguration.usesSyntheticHotKey
                && !launchConfiguration.shouldUseEphemeralApplicationState && launchConfiguration.captureTestSessionID == nil
                && !launchConfiguration.shouldStartManualPasteQA,
            registration: .system(resolveSemanticV: ShortcutKeyResolver.currentCommandC, copyToQueue: true)
        )
        // The one place that wires direct paste to the system. A test session pastes only into the system test host.
        let launchAtLogin: any LaunchAtLoginControlling = launchConfiguration.isForTestsOrManualQA
            ? LaunchAtLoginModel(service: InertLaunchAtLoginService())
            : LaunchAtLoginModel()
        let quickAccessPreferences = QuickAccessPreferences(defaults: preferencesDefaults)
        let environment = AppEnvironment(
            captureSession: captureSession,
            quickAccessPreferences: quickAccessPreferences,
            shortcutCoordinator: shortcutCoordinator,
            queueCopyShortcut: queueCopyShortcut,
            launchAtLogin: launchAtLogin,
            onboardingPreferences: onboardingPreferences,
            linkPreviews: Self.makeLinkPreviews(for: launchConfiguration, preferences: quickAccessPreferences),
            cloudConnections: ProviderConnections(defaults: preferencesDefaults,
                                                  services: launchConfiguration.cloudServices),
            cloudChoices: CloudModelPreferences(defaults: preferencesDefaults)
        )
        self.environment = environment
        #if DEBUG
        if (launchConfiguration.shouldStartManualPasteQA || launchConfiguration.captureTestSessionID != nil),
           processInfo.arguments.contains("--queue-shortcut-trial") {
            if launchConfiguration.shouldStartPhysicalQueueQA,
               let sessionID = launchConfiguration.captureTestSessionID {
                environment.beginQueueShortcutTrial { [weak self, weak environment] status in
                    Self.publishPhysicalQueueQAStatus(
                        sessionID: sessionID, prepared: self?.physicalQueueQAPrepared,
                        remainingQueue: environment?.captureSession.pasteQueue?.entries.map(\.displayTitle) ?? [],
                        authorized: environment?.directPasteAccessState() == .on, bindingStatus: status
                    )
                }
            } else {
                environment.beginQueueShortcutTrial()
            }
        }
        #else
        if launchConfiguration.shouldInitializeCaptureSession {
            environment.beginQueueShortcutTrial()
        }
        #endif

        if launchConfiguration.shouldInitializeCaptureSession {
            initializationTask = Task {
                #if DEBUG
                if let manualPasteQASession {
                    await environment.captureSession.open(manualPasteQA: manualPasteQASession)
                } else {
                    await environment.captureSession.initialize(
                        testSessionID: launchConfiguration.captureTestSessionID,
                        cleanupTestSession: launchConfiguration.shouldCleanupCaptureTestSession,
                        seedSyntheticClips: launchConfiguration.shouldSeedSyntheticClips,
                        seedSyntheticSnippets: launchConfiguration.shouldSeedSyntheticSnippets,
                        fakeTextRecognition: launchConfiguration.usesFakeTextRecognition
                    )
                    if launchConfiguration.shouldSeedSyntheticClips,
                       processInfo.arguments.contains("--seed-paste-queue") {
                        environment.showPasteQueue()
                        _ = await environment.captureSession.preparePhysicalQueueQA()
                    }
                    if launchConfiguration.shouldStartPhysicalQueueQA,
                       let sessionID = launchConfiguration.captureTestSessionID {
                        environment.showPasteQueue()
                        let prepared = await environment.captureSession.preparePhysicalQueueQA()
                        self.physicalQueueQAPrepared = prepared
                        Self.publishPhysicalQueueQAStatus(
                            sessionID: sessionID, prepared: prepared,
                            remainingQueue: environment.captureSession.pasteQueue?.entries.map(\.displayTitle) ?? [],
                            authorized: environment.directPasteAccessState() == .on,
                            bindingStatus: environment.queueShortcutBindingStatus
                        )
                        if prepared, environment.directPasteAccessState() != .on {
                            environment.showEnableDirectPaste()
                            Self.publishPhysicalQueueQAStatus(
                                sessionID: sessionID, prepared: true,
                                remainingQueue: environment.captureSession.pasteQueue?.entries.map(\.displayTitle) ?? [],
                                authorized: environment.directPasteAccessState() == .on,
                                bindingStatus: environment.queueShortcutBindingStatus
                            )
                        }
                    }
                }
                #else
                await environment.captureSession.initialize(
                    testSessionID: launchConfiguration.captureTestSessionID,
                    cleanupTestSession: launchConfiguration.shouldCleanupCaptureTestSession,
                    seedSyntheticClips: launchConfiguration.shouldSeedSyntheticClips
                )
                #endif
            }
        }
        menuBarController = Self.makeMenuBarController(
            environment: environment, launchConfiguration: launchConfiguration,
            canRequestQuit: { [weak self] in self?.isShuttingDown == false }
        )

        let showedOnboarding = (launchConfiguration.shouldForceOnboarding
            || launchConfiguration.shouldPresentOnboardingIfNeeded)
            && environment.showOnboardingIfNeeded(force: launchConfiguration.shouldForceOnboarding)
        if !showedOnboarding {
            if launchConfiguration.shouldShowQuickAccess {
                environment.panelController.show()
            }
            if launchConfiguration.shouldShowLibrary {
                environment.showLibrary()
            }
            if launchConfiguration.shouldShowSettings {
                environment.showSettings()
            }
        }
    }

    #if DEBUG
    /// Publishes no clipboard content: only readiness for the named, isolated QA session. The native host polls this
    /// board so permission failures are distinguishable from focus or shortcut failures.
    private static func publishPhysicalQueueQAStatus(
        sessionID: UUID, prepared: Bool?, remainingQueue: [String], authorized: Bool,
        bindingStatus: PasteQueueShortcut.BindingStatus?
    ) {
        let configuration = CaptureTestConfiguration(id: sessionID)
        let (binding, targetBundleID): (String, String?) = switch bindingStatus {
        case .registered(let target): ("registered", target.bundleIdentifier)
        case .registrationFailed(let status): ("registrationFailed:\(status)", nil)
        case .permissionRequired: ("permissionRequired", nil)
        case .targetUnavailable: ("targetUnavailable", nil)
        case .deliveryUnavailable(let target): ("deliveryUnavailable", target.bundleIdentifier)
        case .inputSourceUnavailable: ("inputSourceUnavailable", nil)
        case .keeptideActive: ("keeptideActive", nil)
        case .queueEmpty: ("queueEmpty", nil)
        case .queueUnavailable: ("queueUnavailable", nil)
        case .servicesUnavailable, nil: ("servicesUnavailable", nil)
        }
        let targetIsHost = targetBundleID == CaptureTestConfiguration.systemTestHostBundleIdentifier
        let state = prepared == nil ? "initializing"
            : prepared == false ? "setupFailed"
            : !authorized ? "needsAccessibility"
            : binding == "registered" && targetIsHost ? "ready"
            : "waitingForBinding"
        configuration.publishPhysicalQueueQAStatus(
            state: state, remainingQueue: prepared == true ? remainingQueue : [],
            authorized: authorized, binding: binding, targetBundleID: targetBundleID
        )
    }
    #endif

    /// The welcome's preferences and capture's, from the defaults this launch uses. The welcome looks for what an
    /// earlier version stored, its recording switch among it, before the launch removes the switch, which nothing reads
    /// any more: Keeptide keeps new copies whenever it runs.
    static func launchPreferences(in defaults: UserDefaults)
        -> (onboarding: OnboardingPreferences, capture: CapturePreferences) {
        let onboarding = OnboardingPreferences(defaults: defaults)
        defaults.removeObject(forKey: OnboardingPreferences.retiredRecordingSwitchKey)
        return (onboarding, CapturePreferences(defaults: defaults))
    }

    /// The link previews of a launch, as `LaunchConfiguration.linkPreviewSource` says: from the web, loaded with
    /// LinkPresentation and kept in the app's caches; synthetic, kept in the UI test session's folder, which its
    /// cleanup removes; or off.
    private static func makeLinkPreviews(for launchConfiguration: LaunchConfiguration,
                                         preferences: QuickAccessPreferences) -> LinkPreviewCenter? {
        let isEnabled: @MainActor () -> Bool = { [weak preferences] in preferences?.loadsLinkPreviews ?? false }
        switch launchConfiguration.linkPreviewSource {
        case .off:
            return nil
        case .synthetic:
            #if DEBUG
            guard let session = launchConfiguration.captureTestSessionID else { return nil }
            let directory = CaptureTestConfiguration(id: session).directory
                .appendingPathComponent("LinkPreviews", isDirectory: true)
            return LinkPreviewCenter(loader: SyntheticLinkMetadataLoader(), store: LinkPreviewStore(directory: directory),
                                     isEnabled: isEnabled)
            #else
            return nil
            #endif
        case .web:
            guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
                return nil
            }
            let store = LinkPreviewStore(directory: caches.appendingPathComponent("LinkPreviews", isDirectory: true))
            return LinkPreviewCenter(loader: SystemLinkMetadataLoader(), store: store, isEnabled: isEnabled, pages: .web)
        }
    }

    /// The status menu, wired to `environment`'s panel, windows and capture session.
    static func makeMenuBarController(environment: AppEnvironment, launchConfiguration: LaunchConfiguration,
                                      canRequestQuit: @escaping () -> Bool) -> MenuBarController {
        MenuBarController(
            showQuickAccess: { environment.panelController.show() },
            toggleQuickAccess: { environment.panelController.toggle() },
            showLibrary: { environment.showLibrary() },
            showSettings: { environment.showSettings() },
            showWelcome: { environment.showOnboarding() },
            captureNotice: { environment.captureSession.captureNotice },
            canRequestQuit: canRequestQuit,
            shouldRegisterHotKey: launchConfiguration.shouldRegisterGlobalHotKey,
            shortcutCoordinator: environment.shortcutCoordinator
        )
    }

    /// UI tests use a deliberately unusual chord and never claim the user's configured shortcut. The same
    /// coordinator remains the single state source consumed by Settings and the menu.
    private static func shortcutRegistration(for configuration: LaunchConfiguration) -> GlobalShortcutRegistration {
        guard configuration.usesSyntheticHotKey else { return .system() }
        var registration = GlobalShortcutRegistration.system(resolveSemanticV: { UInt32(kVK_ANSI_9) })
        let systemRegister = registration.register
        registration.register = { keyCode, modifiers, options, reference in
            systemRegister(
                keyCode,
                AppDelegate.syntheticModifiers(for: modifiers),
                options,
                &reference
            )
        }
        return registration
    }

    static func syntheticModifiers(for modifiers: UInt32) -> UInt32 {
        if modifiers & UInt32(shiftKey) != 0 {
            return UInt32(cmdKey | shiftKey | optionKey | controlKey)
        }
        if modifiers & UInt32(optionKey) != 0 {
            return UInt32(cmdKey | optionKey | shiftKey)
        }
        return UInt32(cmdKey | controlKey | optionKey)
    }

    /// The application menu's Settings… (⌘,), which reaches the delegate through the responder chain.
    @objc func showSettings(_ sender: Any?) {
        environment?.showSettings()
    }

    /// Settings › AI, which a library column offers after a request to a cloud model failed, through the responder
    /// chain.
    @objc func showAISettings(_ sender: Any?) {
        environment?.showSettings(tab: .ai)
    }

    @objc func exportLibrary(_ sender: Any?) {
        environment?.exportLibrary()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        environment?.applicationDidBecomeActive()
    }

    /// Opening Keeptide again, as with a click on its Dock icon, shows the Library. While a window is on screen,
    /// such as Settings, the app comes forward with the windows it has instead.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        environment?.showLibrary()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isShuttingDown else { return .terminateCancel }
        guard let environment else { return .terminateNow }
        isShuttingDown = true
        let initializationTask = initializationTask
        Task {
            await initializationTask?.value
            if let workspace = environment.captureSession.libraryWorkspace,
               !(await workspace.prepareToClose()) {
                isShuttingDown = false
                environment.showLibrary()
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            await environment.captureSession.shutdown()
            if let ephemeralPreferencesSuiteName {
                UserDefaults(suiteName: ephemeralPreferencesSuiteName)?
                    .removePersistentDomain(forName: ephemeralPreferencesSuiteName)
                self.ephemeralPreferencesSuiteName = nil
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc func newDocument(_ sender: Any?) {
        environment?.showLibrary()
        environment?.libraryWindowController.newDocument(sender)
    }

    @objc func searchLibrary(_ sender: Any?) {
        environment?.showLibrary()
        environment?.libraryWindowController.searchLibrary(sender)
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // Unless the library window is the main window, New Snippet, Search Library… and Export Library… come here,
        // and each opens the library. While quick access has the keys they stay off, as the library window's own
        // commands do.
        let opensLibrary = [#selector(newDocument(_:)), #selector(searchLibrary(_:)), #selector(exportLibrary(_:))]
        if let action = menuItem.action, opensLibrary.contains(action), NSApp.keyWindow?.isQuickAccess == true {
            return false
        }
        if menuItem.action == #selector(exportLibrary(_:)) {
            guard let session = environment?.captureSession else { return false }
            return session.exportCoordinator?.canStart == true
                && environment?.libraryIsRecentlyDeleted != true
        }
        return true
    }
}
