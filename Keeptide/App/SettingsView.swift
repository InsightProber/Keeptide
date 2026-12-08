import AppKit
import SwiftUI

/// Five native settings pages backed by the application's shared preference and service models.
struct SettingsView: View {
    @Bindable var model: SettingsModel

    private var lifecycle: LifecycleSettingsModel? { model.lifecycle }

    init(model: SettingsModel) {
        self.model = model
    }

    init(preferences: QuickAccessPreferences, lifecycle: LifecycleSettingsModel? = nil) {
        model = SettingsModel.compatibility(quickAccess: preferences, lifecycle: lifecycle)
    }

    var body: some View {
        TabView(selection: $model.selectedTab) {
            page("GeneralSettingsPage") { generalPage }
                .tabItem { Label(SettingsTab.general.title, systemImage: SettingsTab.general.systemImage) }
                .tag(SettingsTab.general)
            page("ShortcutSettingsPage") { shortcutPage }
                .tabItem { Label(SettingsTab.shortcuts.title, systemImage: SettingsTab.shortcuts.systemImage) }
                .tag(SettingsTab.shortcuts)
            page("PrivacySettingsPage") { privacyPage }
                .tabItem { Label(SettingsTab.privacy.title, systemImage: SettingsTab.privacy.systemImage) }
                .tag(SettingsTab.privacy)
            page("AISettingsPage") { aiPage }
                .tabItem { Label(SettingsTab.ai.title, systemImage: SettingsTab.ai.systemImage) }
                .tag(SettingsTab.ai)
            page("CloudSettingsPage") { cloudPage }
                .tabItem { Label(SettingsTab.iCloud.title, systemImage: SettingsTab.iCloud.systemImage) }
                .tag(SettingsTab.iCloud)
        }
        .frame(minWidth: 600, idealWidth: 600, maxWidth: 600, minHeight: 420)
        .accessibilityIdentifier("SettingsTabs")
        .alert(
            "Shorten History Retention?",
            isPresented: confirmationPresented
        ) {
            Button("Cancel", role: .cancel) { lifecycle?.cancelConfirmation() }
            Button("Apply Shorter Retention", role: .destructive) {
                guard let lifecycle else { return }
                Task { await lifecycle.confirmShortening() }
            }
        } message: {
            if let confirmation = lifecycle?.pendingConfirmation {
                Text(Self.confirmationMessage(historyCount: confirmation.historyCount))
            }
        }
        .sheet(isPresented: $model.showsIgnoredApplications) {
            IgnoredApplicationsView(preferences: model.capture)
        }
    }

    private func page<Content: View>(
        _ identifier: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            content()
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
        }
        .accessibilityIdentifier(identifier)
    }

    private var generalPage: some View {
        @Bindable var preferences = model.quickAccess
        return Form {
            Section {
                Picker("Card size", selection: $preferences.cardSize) {
                    ForEach(CardSize.allCases, id: \.self) { size in
                        Text(size.title).tag(size)
                    }
                }
                .pickerStyle(.radioGroup)
                StripPreview()
                Slider(value: $preferences.selectedCardScale, in: Self.scales, step: 0.01) {
                    Text("Enlarge the selected card")
                } minimumValueLabel: {
                    Text("None")
                } maximumValueLabel: {
                    Text("More")
                }
                .accessibilityValue(Text(Self.enlargement(preferences.selectedCardScale)))
                Toggle("Fade the ends of the strip", isOn: $preferences.fadesStripEnds)
                    .controlSize(.mini)
                Toggle(isOn: $preferences.showsFrequentClips) {
                    Text("Show frequent clips in the strip")
                    Text("Clips you've copied or pasted from Keeptide more than once, and used in the last 90 days, appear to the left of the newest clip.")
                }
                .controlSize(.mini)
                Toggle("Tick on the trackpad as each clip passes", isOn: $preferences.trackpadTicks)
                    .controlSize(.mini)
            } header: {
                Text("Quick Access")
            } footer: {
                Text("Larger cards give each clip more room and larger type. Space always shows the selected clip in full. Ticks play on a Force Touch trackpad while your fingers are on it.")
            }

            if let directPaste = model.directPaste.state {
                directPasteSection(directPaste)
            }

            Section("Application") {
                launchAtLoginControl
                Button("Show Welcome", action: model.actions.showWelcome)
                    .accessibilityIdentifier("ShowWelcomeButton")
                if let exportArchive = model.actions.exportArchive {
                    Button("Export Library…", action: exportArchive)
                        .disabled(!model.canExportLibrary)
                        .help("Available when the local library is open and no export is running.")
                        .accessibilityIdentifier("ExportLibraryButton")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var shortcutPage: some View {
        Form {
            Section {
                Picker("Keyboard shortcut", selection: shortcutSelection) {
                    ForEach(QuickAccessShortcut.allCases, id: \.self) { shortcut in
                        Text(shortcut.displayName).tag(shortcut)
                    }
                }
                .accessibilityIdentifier("GlobalShortcutPicker")
                Text(shortcutStatusDescription)
                    .foregroundStyle(shortcutStatusIsFailure ? .red : .secondary)
                    .accessibilityIdentifier("GlobalShortcutStatus")
            } header: {
                Text("Quick Access")
            } footer: {
                Text("The shortcut follows the V key in your current keyboard input source. If a choice is unavailable, use the menu bar or choose another preset.")
            }
            if let shortcut = model.queueCopyShortcut {
                Section {
                    Picker(WorkflowText.value("Copy Selection to Queue", "复制选区到队列"),
                           selection: Binding(get: { shortcut.selection }, set: { _ = shortcut.apply($0) })) {
                        ForEach(QuickAccessShortcut.allCases, id: \.self) { choice in
                            Text(choice == .disabled ? WorkflowText.value("Off", "关闭") : choice.copyToQueueDisplayName)
                                .tag(choice)
                        }
                    }
                    .accessibilityIdentifier("QueueCopyShortcutPicker")
                    switch shortcut.status {
                    case .unavailable(let choice), .failed(let choice, _):
                        Text(WorkflowText.value("\(choice.copyToQueueDisplayName) is unavailable. Choose another shortcut.",
                                                "\(choice.copyToQueueDisplayName) 不可用，请选择其他快捷键。"))
                            .foregroundStyle(.red)
                    case .disabled, .registered: EmptyView()
                    }
                } header: {
                    Text(WorkflowText.value("Paste Queue", "粘贴队列"))
                } footer: {
                    Text(WorkflowText.value("Copy the current selection into the queue from another app and show the queue window.",
                                            "在其他 App 中将当前选区复制到队列，并显示队列浮窗。"))
                }
            }
        }
        .formStyle(.grouped)
    }

    private var privacyPage: some View {
        @Bindable var preferences = model.quickAccess
        return Form {
            Section("Ignored Apps") {
                HStack {
                    Text(ignoredApplicationsDescription)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Manage Ignored Apps…") { model.presentIgnoredApplications() }
                        .accessibilityIdentifier("ManageIgnoredApplicationsButton")
                }
            }

            Section("History & Storage") {
                if let lifecycle {
                    lifecycleSettings(lifecycle)
                } else {
                    Label("History settings are unavailable", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("LifecycleSettingsUnavailable")
                }
                Text("Saved snippets are not affected by clipboard history retention.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("SavedSnippetRetentionExplanation")
            }

            Section {
                Toggle(isOn: $preferences.loadsLinkPreviews) {
                    Text("Load link previews")
                    Text("Shows a link's page in its preview, and its title and picture on its card and in the library. "
                        + "To get them, Keeptide sends the link to its website, as opening it would.")
                }
                .accessibilityIdentifier("LoadLinkPreviewsToggle")
            } header: {
                Text("Links")
            } footer: {
                Text("Links whose address names this Mac or your local network, or has a parameter that may hold a "
                    + "password, key or token, are never loaded. Turning this off removes the previews Keeptide kept.")
            }
        }
        .formStyle(.grouped)
    }

    /// What the engines on this Mac do: whether Apple Intelligence is there, text recognition, and translation, with
    /// what translating from each of the person's languages into the one translations are made in needs. It reads them
    /// again as it appears and as the language to translate into changes, here or in quick access; the window reads
    /// them again as it opens and as Keeptide becomes active while it shows, as when coming back from System Settings.
    private var aiPage: some View {
        @Bindable var preferences = model.quickAccess
        let ai = model.ai
        // A stored code is not trusted: it is shown as the code quick access would take, or as Last Used.
        let fixedTarget = Binding<String?>(
            get: { preferences.fixedTranslationTarget.flatMap(TranslationTargets.code(of:)) },
            set: { preferences.fixedTranslationTarget = $0 }
        )
        return Form {
            Section {
                Text(ai.appleIntelligence.sentence)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("AppleIntelligenceStatus")
            }

            Section("Text Recognition") {
                Toggle(isOn: $preferences.extractsTextAutomatically) {
                    Text("Extract text automatically")
                    Text("Recognizes text in new images on this Mac, so it's ready and searchable. When off, text is "
                        + "extracted only when you ask.")
                }
                .accessibilityIdentifier("ExtractTextAutomaticallyToggle")
                if let existingImages = model.existingImages {
                    ExistingImagesRow(recognition: existingImages)
                }
                engine(.extractText, identifier: "TextRecognitionEngine", named: "Text recognition engine")
                Picker("Line breaks", selection: $preferences.keepsLineBreaks) {
                    Text("Keep Line Breaks").tag(true)
                    Text("Join Lines into Paragraphs").tag(false)
                }
            }

            Section {
                Picker("Translate to", selection: fixedTarget) {
                    Text("Last Used").tag(String?.none)
                    if !ai.targetChoices.preferred.isEmpty { Divider() }
                    ForEach(ai.targetChoices.preferred) { language in
                        Text(language.name).tag(String?.some(language.code))
                    }
                    if !ai.targetChoices.others.isEmpty { Divider() }
                    ForEach(ai.targetChoices.others) { language in
                        Text(language.name).tag(String?.some(language.code))
                    }
                    // A fixed language Translate to doesn't list: before Translation's languages are read, or one it
                    // doesn't offer, which translations then aren't made in.
                    if let unlisted = ai.unlistedFixedTarget {
                        Divider()
                        Text(ai.choicesAreKnown ? "\(unlisted.name) (Not Available on This Mac)" : unlisted.name)
                            .tag(String?.some(unlisted.code))
                    }
                }
                Toggle(isOn: $preferences.translatesAutomatically) {
                    Text("Translate automatically")
                    Text("Translates new text in other languages into your target language on this Mac. When off, "
                        + "text is translated only when you ask.")
                }
                .accessibilityIdentifier("TranslateAutomaticallyToggle")
                if translationEngineIsCloudModel {
                    Text("Automatic translation runs on this Mac. Cloud models are used only when you ask.")
                        .foregroundStyle(.secondary)
                }
                engine(.translate, identifier: "TranslationEngine", named: "Translation engine")
                LabeledContent {
                    Button("Manage in System Settings…") { ai.manageLanguages() }
                        .help("Opens Language & Region, where Translation Languages… downloads and removes languages.")
                } label: {
                    Text("Languages on this Mac")
                    // Said before the languages, so VoiceOver hears what they are translated into first.
                    if let target = ai.target { Text("Into \(target.name)") }
                }
                if ai.target != nil, ai.languages.isEmpty {
                    Text("Languages you add in Language & Region show here.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(ai.languages) { row in
                        if row.offersDownload {
                            // The name says what the row needs, as a row without Download… does; the button is its
                            // own element, which says whose languages it downloads.
                            LabeledContent {
                                HStack(spacing: 8) {
                                    Text(row.status).accessibilityHidden(true)
                                    let download = FailureAction.downloadLanguages(row.pair)
                                    Button(download.title) { ai.download(row) }
                                        .help(download.help)
                                        .accessibilityLabel("Download \(row.name)")
                                        .accessibilityInputLabels(["Download", "Download \(row.name)"])
                                }
                            } label: {
                                Text(row.name).accessibilityLabel(row.spokenName)
                            }
                        } else {
                            LabeledContent(row.name, value: row.status)
                                .accessibilityElement(children: .ignore)
                                .accessibilityAddTraits(.isStaticText)
                                .accessibilityLabel(row.spokenName)
                        }
                    }
                }
            } header: {
                Text("Translation")
            }

            if let cloudModels = model.cloudModels {
                CloudModelsSection(model: cloudModels,
                                   translationTarget: ai.target.map { Locale.Language(identifier: $0.code) },
                                   keepsLineBreaks: preferences.keepsLineBreaks)
                CloudPrivacySection(model: cloudModels)
            }

            if let savedResults = model.savedResults {
                Section {
                    SavedResultsRow(clearing: savedResults)
                } header: {
                    Text("Saved Results")
                } footer: {
                    Text(SavedResultsWords.footer)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .cloudModelsPage(model.cloudModels)
        .task { await ai.refresh() }
        // Over the Settings window, the system asks to download a row's languages.
        .languageDownload(ai.languageDownload) { [ai] download in Task { await ai.languageDownloadEnded(download) } }
        .task(id: model.existingImages.map(ObjectIdentifier.init)) { await model.existingImages?.refreshCount() }
        .onChange(of: preferences.fixedTranslationTarget) { Task { await ai.refresh() } }
        .onChange(of: preferences.translationTarget) { Task { await ai.refresh() } }
    }

    /// Whether Translation's Engine menu names a cloud model. Automatic translation doesn't use one.
    private var translationEngineIsCloudModel: Bool {
        if case .cloud? = model.cloudModels?.engine(for: .translate).choice { true } else { false }
    }

    /// The engine a capability uses: a menu of this Mac and the cloud models set up, once a provider has a key, and
    /// until then this Mac's own, which VoiceOver reads as the language rows read, what it is and then which.
    @ViewBuilder
    private func engine(_ task: DerivedTextOperation, identifier: String, named name: String) -> some View {
        if let cloudModels = model.cloudModels, let menu = cloudModels.engineMenu(for: task) {
            EngineMenu(task: task, spokenName: name, content: menu) { cloudModels.setEngine($0, for: task) }
        } else {
            LabeledContent("Engine", value: "On This Mac")
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel("\(name), On This Mac")
                .accessibilityIdentifier(identifier)
        }
    }

    private var cloudPage: some View {
        Form {
            Section {
                Label("iCloud is not available in this build", systemImage: "icloud.slash")
                    .font(.headline)
                    .accessibilityIdentifier("CloudUnavailableTitle")
                Text("Your library is stored locally on this Mac.")
                    .accessibilityIdentifier("LocalLibraryExplanation")
                Text("Clipboard history, saved snippets, search, and the Library continue to work without iCloud.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var launchAtLoginControl: some View {
        switch model.launchAtLogin.state {
        case .unavailable:
            Label("Open at Login is unavailable in this build", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("LaunchAtLoginUnavailable")
        default:
            Toggle("Open Keeptide at Login", isOn: launchAtLoginEnabled)
                .disabled(model.launchAtLogin.isBusy)
                .accessibilityIdentifier("LaunchAtLoginToggle")
            if model.launchAtLogin.state == .requiresApproval {
                Text("Allow Keeptide in System Settings > General > Login Items.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if case .failed(_, let message) = model.launchAtLogin.state {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var shortcutSelection: Binding<QuickAccessShortcut> {
        Binding(
            get: { model.shortcut.selection },
            set: { _ = model.shortcut.apply($0) }
        )
    }

    /// Whether the current process is verified to send the paste keystroke, and how to open the system setup when not.
    private func directPasteSection(_ state: DirectPasteAccessState) -> some View {
        Section {
            LabeledContent("Paste into the app you were using") {
                Text(Self.directPasteStatus(state))
                    .accessibilityIdentifier("DirectPasteStatus")
            }
            switch state {
            case .off:
                Button("Turn On Direct Paste…", action: model.directPaste.turnOn)
                    .accessibilityIdentifier("TurnOnDirectPasteButton")
            case .on:
                EmptyView()
            }
        } header: {
            Text("Direct Paste")
        } footer: {
            Text(Self.directPasteFooter(model.directPaste.setup))
        }
    }

    static func directPasteStatus(_ state: DirectPasteAccessState) -> String {
        switch state {
        case .on: "On"
        case .off: "Off"
        }
    }

    /// Where to allow Keeptide on this macOS, what the access is for, and what to do when a grant made for an earlier
    /// build of Keeptide still shows but no longer applies.
    static func directPasteFooter(_ setup: DirectPasteSetup) -> String {
        let use = "Keeptide uses this access only to press ⌘C when you ask to copy a selection into Paste Queue, "
            + "or ⌘V after you choose what to paste."
        return switch setup {
        case .accessibility, .deviceControl:
            "Return and a double click paste the selected clip into the app you were using. This needs Keeptide "
                + "turned on in \(setup.path), and takes effect once Keeptide reopens. \(use) If Keeptide is already on "
                + "there but direct paste stays off, remove it from the list with −, add it again with +, and reopen "
                + "Keeptide."
        case .appProtectionOverride:
            "Return and a double click paste the selected clip into the app you were using. Choose Turn On Direct "
                + "Paste…, then in \(setup.path) add Keeptide with + and click Override System Protections. \(use) "
                + "Keeptide stays in copy mode until macOS verifies this permission. If direct paste stays off, remove "
                + "Keeptide from the list with −, add it again with +, and reopen Keeptide."
        }
    }

    private var launchAtLoginEnabled: Binding<Bool> {
        Binding(
            get: {
                [.enabled, .requiresApproval].contains(model.launchAtLogin.state.actualStatus)
            },
            set: { enabled in Task { await model.launchAtLogin.setEnabled(enabled) } }
        )
    }

    private var ignoredApplicationsDescription: String {
        let count = model.capture.excludedApplications.count
        return count == 0 ? "No ignored applications" : "\(count) ignored application\(count == 1 ? "" : "s")"
    }

    private var shortcutStatusDescription: String {
        switch model.shortcut.status {
        case .disabled: "The global shortcut is off. Quick Access remains available from the menu bar."
        case .registered(let shortcut): "\(shortcut.displayName) is ready."
        case .unavailable(let shortcut): "\(shortcut.displayName) is unavailable. Choose another preset or use the menu bar."
        case .failed(let shortcut, _): "Keeptide could not register \(shortcut.displayName). Choose another preset or use the menu bar."
        }
    }

    private var shortcutStatusIsFailure: Bool {
        switch model.shortcut.status {
        case .unavailable, .failed: true
        case .disabled, .registered: false
        }
    }

    @ViewBuilder
    private func lifecycleSettings(_ model: LifecycleSettingsModel) -> some View {
        Picker("Keep clipboard history", selection: retentionOption(model)) {
            Text("1 day").tag(LifecycleRetentionOption.oneDay)
            Text("7 days").tag(LifecycleRetentionOption.sevenDays)
            Text("30 days").tag(LifecycleRetentionOption.thirtyDays)
            Text("90 days").tag(LifecycleRetentionOption.ninetyDays)
            Text("1 year").tag(LifecycleRetentionOption.oneYear)
            Text("Custom…").tag(LifecycleRetentionOption.custom)
            Text("Forever").tag(LifecycleRetentionOption.permanent)
        }
        .disabled(model.phase == .evaluatingImpact || model.phase == .applying)
        .accessibilityIdentifier("HistoryRetentionPicker")

        if model.selectedOption == .custom {
            HStack {
                TextField("Days", text: customDays(model))
                    .frame(width: 88)
                    .accessibilityIdentifier("CustomRetentionDays")
                Text("days")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply") { Task { await model.submitCustomRetention() } }
                    .disabled(model.phase == .evaluatingImpact || model.phase == .applying)
                    .accessibilityIdentifier("ApplyCustomRetention")
            }
        }

        if model.requiresRetentionReview {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    "The saved retention setting could not be read. Keeptide is keeping history forever until you review it.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
                Button("Confirm Keep Forever") {
                    Task { await model.selectRetention(.permanent) }
                }
                .accessibilityIdentifier("ReviewRetentionSetting")
            }
            .accessibilityIdentifier("RetentionReviewRequired")
        }

        if model.phase == .evaluatingImpact {
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text("Checking affected clips…")
                    .foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("RetentionImpactProgress")
        }

        if let message = model.message {
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .accessibilityIdentifier("LifecycleSettingsMessage")
        }

        Toggle("Warn when Keeptide storage grows large", isOn: warningEnabled(model))
            .accessibilityIdentifier("StorageWarningToggle")
        if model.warningIsEnabled {
            Stepper(
                "Warn at \(model.warningLimitGiB) GiB",
                value: warningGiB(model),
                in: 1...1_024
            )
            .accessibilityIdentifier("StorageWarningLimit")
        }
        Text("This is a warning only, not a storage quota. Keeptide never deletes saved content to stay below it.")
            .font(.caption)
            .foregroundStyle(.secondary)

        HStack {
            if let usage = model.usage {
                Text(Self.usageDescription(usage))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("StorageUsageSummary")
            } else {
                Text("Storage usage has not been measured.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Refresh Usage") { Task { await model.refreshUsage() } }
                .disabled(model.isRefreshingUsage)
                .accessibilityIdentifier("RefreshStorageUsage")
        }
    }

    private var confirmationPresented: Binding<Bool> {
        Binding(
            get: { lifecycle?.pendingConfirmation != nil },
            // Alert buttons own the transition. Treating SwiftUI's automatic dismissal write as
            // cancellation can race the confirmation Task and discard the exact staged change.
            set: { _ in }
        )
    }

    private func retentionOption(_ model: LifecycleSettingsModel) -> Binding<LifecycleRetentionOption> {
        Binding(
            get: { model.selectedOption },
            set: { option in Task { await model.selectOption(option) } }
        )
    }

    private func customDays(_ model: LifecycleSettingsModel) -> Binding<String> {
        Binding(get: { model.customDays }, set: { model.customDays = $0 })
    }

    private func warningEnabled(_ model: LifecycleSettingsModel) -> Binding<Bool> {
        Binding(get: { model.warningIsEnabled }, set: { model.setWarningEnabled($0) })
    }

    private func warningGiB(_ model: LifecycleSettingsModel) -> Binding<Int> {
        Binding(get: { model.warningLimitGiB }, set: { model.setWarningLimitGiB($0) })
    }

    static func confirmationMessage(historyCount: Int) -> String {
        let clips = historyCount == 1 ? "1 active clip" : "\(historyCount) active clips"
        return "This will expire \(clips) from clipboard history. Saved snippets are kept."
    }

    static func usageDescription(_ report: StorageUsageReport) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let amount = formatter.string(fromByteCount: Int64(clamping: report.totalAllocatedBytes))
        return report.isPartialCoverage ? "At least \(amount) used" : "\(amount) used"
    }

    /// The enlargement slider's range: the one the strip's style keeps the scale in.
    private static let scales = Double(StripStyle.scaleRange.lowerBound)...Double(StripStyle.scaleRange.upperBound)

    /// What VoiceOver reads for the enlargement: "None" where the selected card is drawn as large as the others, and
    /// otherwise how much larger it is in whole percent, such as "12% larger".
    static func enlargement(_ scale: Double) -> String {
        let normalized = scale.isFinite ? min(max(scale, scales.lowerBound), scales.upperBound)
            : Double(StripStyle.standard.selectedScale)
        let percent = Int(((normalized - 1) * 100).rounded())
        return percent == 0 ? "None" : "\(percent)% larger"
    }
}

extension CardSize {
    /// The name the Settings window gives the size.
    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }
}

/// A small, inert picture of the strip as it opens, on the band's opaque tray: the newest card selected at the band's
/// left end, which is hard, the next one beside it, and a third cut off by the right edge. Each card's accent washes in
/// from its top, as the strip's cards take theirs from their collections or their apps, and the light in the selected
/// card's accent lies behind it. It is the same for every card size.
private struct StripPreview: View {
    private static let card = CGSize(width: 52, height: 57)
    /// The medium card the miniature is drawn after, and how much smaller the miniature is.
    private static let medium = StripLayout.cardDimensions(for: .medium)
    private static let scale = card.width / medium.frame.width
    /// A card's corners, its wash and the light behind the selected card, in proportion to a medium card's.
    private static let cornerRadius = medium.radius * scale
    private static let wash = (70 * scale).rounded()
    private static let light = CGSize(width: QuickAccessGlow.mediumSize.width * scale,
                                      height: QuickAccessGlow.mediumSize.height * scale)
    /// The accents of an orange app, a yellow one and a blue one.
    private static let accents: [HeaderTint.RGB] = [0xB85410, 0xE3B528, 0x2563C9].map { HeaderTint.RGB(hex: $0) }
    private static let gap: CGFloat = 8
    /// How far in from the band's edges the first card rests.
    private static let inset: CGFloat = 10
    /// The band shows two cards and half of a third.
    private static let band = CGSize(width: inset + 2 * (card.width + gap) + card.width / 2,
                                     height: card.height + 2 * inset)
    private static let bandRadius: CGFloat = 12

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var isDark: Bool { colorScheme == .dark }
    private var increasedContrast: Bool { contrast == .increased }

    var body: some View {
        HStack(spacing: Self.gap) {
            ForEach(0..<3, id: \.self) { index in
                ZStack {
                    StripFrameView.paper(dark: isDark)
                    CardWash(accent: .app(Self.accents[index]), height: Self.wash)
                }
                .frame(width: Self.card.width, height: Self.card.height)
                .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .strokeBorder(StripFrameView.edge(dark: isDark, increasedContrast: increasedContrast),
                                      lineWidth: 0.5)
                }
                // A light card stands on the light tray by a faint shadow, as in the strip.
                .shadow(color: isDark ? .clear : Color(.sRGB, red: 20 / 255, green: 24 / 255, blue: 40 / 255,
                                                       opacity: 0.07),
                        radius: 2.5, y: 1.5)
                .overlay {
                    // The ring keeps to the card's corners, 4 pt out.
                    if index == 0 {
                        RoundedRectangle(cornerRadius: Self.cornerRadius + 4, style: .continuous)
                            .strokeBorder(Color(nsColor: .controlAccentColor), lineWidth: 2)
                            .padding(-4)
                    }
                }
            }
        }
        .padding(.leading, Self.inset)
        .frame(width: Self.band.width, height: Self.band.height, alignment: .leading)
        .background { light }
        .background(Color(nsColor: QuickAccessBandSurface.fill(dark: isDark)))
        .clipShape(.rect(cornerRadius: Self.bandRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.bandRadius, style: .continuous)
                .strokeBorder(Color(nsColor: QuickAccessBandSurface.edge(dark: isDark,
                                                                         increasedContrast: increasedContrast)),
                              lineWidth: 1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }

    /// The light behind the selected card, in its accent and as strong as the strip draws it, centred on the card.
    private var light: some View {
        let color = Self.accents[0]
        let peak = QuickAccessGlow.peakOpacity(of: color, dark: isDark, increasedContrast: increasedContrast)
        let stops = (0...12).map { step in
            let t = CGFloat(step) / 12
            return Gradient.Stop(color: color.color.opacity(peak * QuickAccessGlow.falloff(t)), location: t)
        }
        return EllipticalGradient(stops: stops, center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
            .frame(width: Self.light.width, height: Self.light.height)
            .position(x: Self.inset + Self.card.width / 2, y: Self.band.height / 2)
    }
}

/// Settings › AI's line for the results the library keeps: Clear Saved Results…, which asks first, and what clearing
/// came to.
private struct SavedResultsRow: View {
    let clearing: SavedResultsClearing
    @State private var confirms = false

    var body: some View {
        // Side by side rather than labelled, so that VoiceOver names the button by what it does.
        HStack {
            Text(SavedResultsWords.status(clearing.phase))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("SavedResultsStatus")
            Spacer()
            Button(SavedResultsWords.clear) { confirms = true }
                .disabled(clearing.phase == .clearing)
                .accessibilityIdentifier("ClearSavedResultsButton")
        }
        .confirmationDialog(SavedResultsWords.confirmTitle, isPresented: $confirms) {
            Button(SavedResultsWords.confirm, role: .destructive) { clearing.start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(SavedResultsWords.confirmMessage)
        }
        // VoiceOver hears how it went.
        .onChange(of: clearing.phase) { _, phase in
            switch phase {
            case .cleared, .failed: AccessibilityNotification.Announcement(SavedResultsWords.status(phase)).post()
            case .idle, .clearing: break
            }
        }
    }
}

/// What Settings › AI says of the results the library keeps, and of clearing them.
enum SavedResultsWords {
    static let clear = "Clear Saved Results…"
    static let confirm = "Clear Saved Results"
    static let confirmTitle = "Clear all saved results?"
    static let confirmMessage = "The text read from images and the translations kept on this Mac are removed, and "
        + "images can't be found by their text until it's read again. Clips and snippets aren't changed. This can't "
        + "be undone."
    static let footer = "Text read from images, and translations, are kept on this Mac beside the clips they were "
        + "made from, so that they show at once and images can be found by their text."

    static func status(_ phase: SavedResultsClearing.Phase) -> String {
        switch phase {
        case .idle: "Text read from images, and translations"
        case .clearing: "Clearing…"
        case .cleared(0): "There were no saved results."
        case .cleared(1): "Cleared 1 saved result."
        case .cleared(let count): "Cleared \(count.formatted()) saved results."
        case .failed: "Saved results couldn't be cleared. Try again."
        }
    }
}

/// Settings › AI's line for the library's images without text: how many there are, and Recognize Existing Images…;
/// or how far a run has got, with Pause or Resume, and Stop.
private struct ExistingImagesRow: View {
    let recognition: ExistingImageRecognition
    @State private var confirms = false

    var body: some View {
        switch recognition.phase {
        case .idle:
            LabeledContent {
                Button(ExistingImagesWords.recognize) { confirms = true }
                    // Nothing is confirmed until they are counted, and nothing is read without any.
                    .disabled((recognition.remaining ?? 0) == 0)
                    .accessibilityIdentifier("RecognizeExistingImagesButton")
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ExistingImagesWords.count(recognition.count))
                    if recognition.stoppedEarly { Text(ExistingImagesWords.stoppedEarly) }
                }
                .foregroundStyle(.secondary)
            }
            .confirmationDialog(ExistingImagesWords.confirmTitle(recognition.remaining ?? 0),
                                isPresented: $confirms) {
                Button("Recognize") { recognition.start() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(ExistingImagesWords.confirmMessage)
            }
        case .running, .paused:
            let progress = ExistingImagesWords.progress(recognition.phase, done: recognition.done,
                                                        total: recognition.total)
            let isPaused = recognition.phase == .paused(.person)
            VStack(alignment: .leading, spacing: 6) {
                Group {
                    // Until the run has listed the images, it can't say how far it has got.
                    if recognition.total == 0 {
                        ProgressView()
                    } else {
                        ProgressView(value: Double(recognition.done), total: Double(recognition.total))
                    }
                }
                .progressViewStyle(.linear)
                .accessibilityLabel(ExistingImagesWords.progressLabel)
                .accessibilityValue(progress)
                HStack {
                    // VoiceOver reads it as the bar's value.
                    Text(progress)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Spacer()
                    // One button, so that the focus stays on it as it pauses and resumes.
                    Button(isPaused ? "Resume" : "Pause") {
                        if isPaused { recognition.resume() } else { recognition.pause() }
                    }
                    .help(isPaused ? ExistingImagesWords.resumeHelp : ExistingImagesWords.pauseHelp)
                    Button("Stop") { recognition.stop() }
                        .help(ExistingImagesWords.stopHelp)
                }
            }
        }
    }
}
