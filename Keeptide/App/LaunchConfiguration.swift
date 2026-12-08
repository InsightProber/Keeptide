import Foundation

struct LaunchConfiguration: Sendable {
    let shouldRegisterGlobalHotKey: Bool
    let shouldShowQuickAccess: Bool
    let shouldShowLibrary: Bool
    let shouldShowSettings: Bool
    let usesSyntheticHotKey: Bool
    /// Normal launches may show the welcome window when its version has not been completed. Automated and manual
    /// QA launches stay deterministic and quiet unless an isolated UI test explicitly asks for it.
    let shouldPresentOnboardingIfNeeded: Bool
    let shouldForceOnboarding: Bool
    let shouldUseEphemeralApplicationState: Bool
    let shouldInitializeCaptureSession: Bool
    let captureTestSessionID: UUID?
    let shouldCleanupCaptureTestSession: Bool
    let shouldSeedSyntheticClips: Bool
    /// `--seed-synthetic-snippets` with the clips: two collections and three snippets as well, for UI tests of the
    /// quick-access lists.
    let shouldSeedSyntheticSnippets: Bool
    /// `--fake-text-recognition`: text in images is recognized by a stand-in that finds the same synthetic text in
    /// any image, for UI tests. Debug builds and test sessions only.
    let usesFakeTextRecognition: Bool
    /// `--fake-link-previews`: links' previews come from a stand-in that loads nothing, for UI tests. Debug builds and
    /// test sessions only; any other test session loads none.
    let usesFakeLinkPreviews: Bool
    /// `--manual-paste-qa`, for checking direct paste by hand: a throwaway library of harmless clips in place of the
    /// user's, and no recording. Debug builds only, and never under UI tests or XCTest.
    let shouldStartManualPasteQA: Bool
    /// A signed, opt-in Debug run of the real queue shortcut against the native system-test host. It is valid only
    /// with its own capture-test session and the explicit shortcut-trial flag, so it never opens the user's library.
    let shouldStartPhysicalQueueQA: Bool
    /// `--synthetic-cloud-models`: cloud model providers are synthetic stand-ins, so that UI tests can add, check and
    /// remove keys, and send requests, without a provider. Debug builds and UI tests only.
    let usesSyntheticCloudModels: Bool

    /// Whether this launch is for tests or for checking direct paste by hand, which leave Launch at Login, the
    /// keychain, the cloud model providers and the pages of links alone.
    var isForTestsOrManualQA: Bool {
        shouldUseEphemeralApplicationState || captureTestSessionID != nil || shouldStartManualPasteQA
    }

    /// Where this launch keeps API keys and how it lists models: in the Mac's keychain and from the providers, for a
    /// person's launch; in memory and from none for tests or a manual check, or from synthetic providers when a Debug
    /// build's UI test asks for them.
    var cloudServices: CloudServices {
        isForTestsOrManualQA ? .inMemory(syntheticProviders: usesSyntheticCloudModels) : .system
    }

    init(arguments: [String], environment: [String: String]) {
        let isUITesting = arguments.contains("--ui-testing")
        usesSyntheticHotKey = isUITesting && arguments.contains("--synthetic-hotkey")
        let isRunningTests = Self.isRunningTests(environment)
        shouldRegisterGlobalHotKey = (usesSyntheticHotKey || !isRunningTests)
            && !arguments.contains("--disable-global-hotkey")
        shouldShowQuickAccess = arguments.contains("--show-quick-access")
        shouldShowLibrary = arguments.contains("--show-library")
        shouldShowSettings = arguments.contains("--show-settings")

        #if DEBUG
        let isolatesPhysicalQueueQARequest = arguments.contains("--physical-queue-qa")
            && !isUITesting && !isRunningTests
        let requestsPhysicalQueueQA = isolatesPhysicalQueueQARequest
            && arguments.contains("--queue-shortcut-trial")
        captureTestSessionID = (isUITesting || requestsPhysicalQueueQA)
            ? (try? CaptureTestConfiguration.parse(arguments))?.id : nil
        shouldStartPhysicalQueueQA = requestsPhysicalQueueQA && captureTestSessionID != nil
        shouldCleanupCaptureTestSession = captureTestSessionID != nil && arguments.contains("--cleanup-capture-test-session")
        shouldSeedSyntheticClips = isUITesting && captureTestSessionID != nil
            && arguments.contains("--seed-synthetic-clips")
        shouldSeedSyntheticSnippets = shouldSeedSyntheticClips && arguments.contains("--seed-synthetic-snippets")
        usesFakeTextRecognition = isUITesting && captureTestSessionID != nil
            && arguments.contains("--fake-text-recognition")
        usesFakeLinkPreviews = isUITesting && captureTestSessionID != nil
            && arguments.contains("--fake-link-previews")
        shouldStartManualPasteQA = arguments.contains("--manual-paste-qa") && !isUITesting && !isRunningTests
        usesSyntheticCloudModels = isUITesting && arguments.contains("--synthetic-cloud-models")
        #else
        captureTestSessionID = nil
        shouldCleanupCaptureTestSession = false
        shouldSeedSyntheticClips = false
        shouldSeedSyntheticSnippets = false
        usesFakeTextRecognition = false
        usesFakeLinkPreviews = false
        shouldStartManualPasteQA = false
        shouldStartPhysicalQueueQA = false
        let isolatesPhysicalQueueQARequest = false
        usesSyntheticCloudModels = false
        #endif
        shouldForceOnboarding = captureTestSessionID != nil && arguments.contains("--show-onboarding")
        shouldUseEphemeralApplicationState = captureTestSessionID == nil
            && (isUITesting || isRunningTests || isolatesPhysicalQueueQARequest)
        shouldPresentOnboardingIfNeeded = !isRunningTests && !isUITesting && !shouldStartManualPasteQA
            && !isolatesPhysicalQueueQARequest
        shouldInitializeCaptureSession = captureTestSessionID != nil
            || (!isRunningTests && !isUITesting && !isolatesPhysicalQueueQARequest)
    }

    /// Where link previews come from: synthetic ones, which load nothing, for a UI test session that asks for them;
    /// none for any other test, test session or manual check; the web for the app itself.
    var linkPreviewSource: LinkPreviewSource {
        if usesFakeLinkPreviews { return .synthetic }
        return isForTestsOrManualQA ? .off : .web
    }

    /// Whether XCTest runs in the process `environment` belongs to, as in the app that hosts the unit tests.
    static func isRunningTests(_ environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
    }
}

/// Where a launch's link previews come from.
enum LinkPreviewSource: Equatable {
    /// No previews: nothing is loaded.
    case off
    /// Synthetic previews, which load nothing.
    case synthetic
    /// Pages loaded from the web.
    case web
}
