import SwiftUI

/// What the sheets say of the choices for cloud models: what goes to them, and when.
private let sentWhenAsked = "Quick access and the library send what you ask them to read or translate to the models "
    + "chosen here, asking first as Privacy & Usage says."

/// Settings › AI's Cloud Models section: Add API Key…, then a row for each provider saying how its connection stands,
/// with Set Up… or Edit…, then Prompts…, and below, what sending to a provider means. The times the rows name stay
/// current each minute while the section shows.
struct CloudModelsSection: View {
    let model: CloudModelsSettings
    /// The language translations are made in, which the prompts' examples translate into, when the page knows it.
    var translationTarget: Locale.Language?
    /// Whether the text in an image keeps its line breaks, as the prompts' examples lay it out.
    var keepsLineBreaks: Bool

    var body: some View {
        Section {
            Button("Add API Key…") { model.showAddingKey() }
                .accessibilityIdentifier("AddAPIKeyButton")
            ForEach(model.rows) { row in
                LabeledContent {
                    Button(row.hasKey ? "Edit…" : "Set Up…") {
                        if row.hasKey {
                            model.showEditing(row.provider)
                        } else {
                            model.showAddingKey(for: row.provider)
                        }
                    }
                    .accessibilityLabel(row.hasKey ? "Edit \(row.name) API Key…" : "Set Up \(row.name)…")
                    .accessibilityIdentifier("CloudProviderButton-\(row.provider.rawValue)")
                } label: {
                    Text(row.name)
                    TimelineView(.everyMinute) { _ in
                        Text(model.status(of: row.provider).summary)
                    }
                    .accessibilityIdentifier("CloudProviderStatus-\(row.provider.rawValue)")
                }
            }
            Button("Prompts…") {
                model.showPrompts(translatingInto: translationTarget, keepsLineBreaks: keepsLineBreaks)
            }
            .accessibilityIdentifier("PromptsButton")
        } header: {
            Text("Cloud Models")
        } footer: {
            Text("""
                Requests go directly from this Mac to the provider you choose, with your API key. The provider's \
                pricing and data policies apply. Keeptide doesn't run a server, and clips are sent only when you ask \
                quick access or the library.
                """)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("CloudModelsFootnote")
        }
    }
}

extension View {
    /// What Settings' Cloud Models section needs of the page that shows it, when the section is there: the sheets it
    /// opens, and listing again what is a day old as the page appears.
    @ViewBuilder
    func cloudModelsPage(_ model: CloudModelsSettings?) -> some View {
        if let model {
            modifier(CloudModelsPage(model: model))
        } else {
            self
        }
    }
}

private struct CloudModelsPage: ViewModifier {
    @Bindable var model: CloudModelsSettings

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.sheet) { sheet in
                switch sheet {
                case .adding(let setup): AddAPIKeySheet(model: setup)
                case .editing(let editor): EditAPIKeySheet(model: editor)
                case .prompts(let editor): PromptsSheet(model: editor)
                }
            }
            .task { await model.refreshStale() }
    }
}

/// The Add API Key sheet, which Replace Key… opens too: the key pasted and checked, the provider it is for, whether the
/// provider takes it, the model for each task and whether to use the provider by default, and Done, which keeps them.
/// While the key is being kept, nothing in it changes and it doesn't close.
struct AddAPIKeySheet: View {
    @Bindable var model: KeySetupModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text(model.replacing.map { "Replace \($0.displayName) API Key" } ?? "Add API Key")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 16)
            Form {
                Section {
                    providerRow
                    SecureField("API Key", text: $model.pasted, prompt: Text("Paste the key"))
                        .disabled(model.isSaving)
                        .onSubmit { if model.canConnect { model.connect() } }
                        .accessibilityIdentifier("APIKeyField")
                    if let problem = model.keyProblem {
                        ProblemLabel(problem)
                            .accessibilityIdentifier("APIKeyProblem")
                    }
                    if let replacement = model.replacement {
                        Text(replacement)
                            .foregroundStyle(.secondary)
                    }
                    connectionRow
                }
                if case .connected = model.connection, let provider = model.provider {
                    Section {
                        menuRow(.translate, titled: "Translation")
                        menuRow(.extractText, titled: "Text Recognition")
                        defaultToggle(.translate, named: "translation", provider: provider)
                        defaultToggle(.extractText, named: "text recognition", provider: provider)
                    } header: {
                        Text("Models")
                    } footer: {
                        Text(sentWhenAsked)
                            .foregroundStyle(.secondary)
                    }
                    .disabled(model.isSaving)
                }
            }
            .formStyle(.grouped)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                // What went wrong keeping the key is said beside Done, where it can't be missed.
                if let problem = model.saveProblem {
                    ProblemLabel(problem)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("SaveProblem")
                }
                HStack {
                    Spacer()
                    if model.isSaving {
                        ProgressView().controlSize(.small)
                        Text("Saving…")
                    }
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.isSaving)
                        .accessibilityIdentifier("AddAPIKeyCancelButton")
                    Button("Done") {
                        Task { if await model.save() { dismiss() } }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
                    .accessibilityIdentifier("AddAPIKeyDoneButton")
                }
            }
            .padding(16)
        }
        .frame(minWidth: 480, idealWidth: 480, minHeight: 360, idealHeight: 500)
        .interactiveDismissDisabled(model.isSaving)
        // However the sheet closes, a connection still under way is let go.
        .onDisappear { model.cancel() }
        .onChange(of: model.connection) { _, connection in
            switch connection {
            case .connected, .failed: AccessibilityNotification.Announcement(Self.saying(connection)).post()
            case .idle, .connecting: break
            }
        }
        .onChange(of: model.saveProblem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
    }

    /// The provider the key is for: the one being replaced, as it is, or one to choose, told from the key if it can be.
    @ViewBuilder private var providerRow: some View {
        if let replacing = model.replacing {
            LabeledContent("Provider", value: replacing.displayName)
        } else {
            Picker("Provider", selection: Binding(get: { model.provider }, set: { provider in
                if let provider { model.choose(provider) }
            })) {
                if model.provider == nil { Text("Choose a Provider").tag(ProviderPreset.ID?.none) }
                ForEach(ProviderPreset.all, id: \.id) { preset in
                    Text(preset.displayName).tag(ProviderPreset.ID?.some(preset.id))
                }
            }
            .disabled(model.isSaving)
            .accessibilityIdentifier("ProviderPicker")
        }
    }

    /// A task's model, chosen from its menu.
    private func menuRow(_ task: DerivedTextOperation, titled title: String) -> some View {
        let selection = chosenModel(for: task)
        return LabeledContent(title) {
            ModelMenuButton(menu: model.menu(for: task), selection: selection.wrappedValue,
                            identifier: "AddAPIKeyModelMenu-\(task.rawValue)") { selection.wrappedValue = $0 }
        }
    }

    /// Whether `task` is to use the provider by default, and, while it is to without a model, that one is to be chosen
    /// first, as Done waits for.
    @ViewBuilder private func defaultToggle(_ task: DerivedTextOperation, named name: String,
                                            provider: ProviderPreset.ID) -> some View {
        let isOn = usesProvider(for: task)
        Toggle("Use \(provider.displayName) for \(name) by default", isOn: isOn)
            .accessibilityIdentifier("AddAPIKeyDefaultToggle-\(task.rawValue)")
        if isOn.wrappedValue, chosenModel(for: task).wrappedValue == nil {
            Text("Choose a model for \(name) first.")
                .foregroundStyle(.secondary)
        }
    }

    private func chosenModel(for task: DerivedTextOperation) -> Binding<String?> {
        switch task {
        case .translate: $model.translationModel
        case .extractText: $model.textRecognitionModel
        }
    }

    private func usesProvider(for task: DerivedTextOperation) -> Binding<Bool> {
        switch task {
        case .translate: $model.useForTranslation
        case .extractText: $model.useForTextRecognition
        }
    }

    /// Where connecting with the key stands: Connect for a key that waits for it, progress, how many models the
    /// provider listed, or what went wrong, with Try Again.
    @ViewBuilder private var connectionRow: some View {
        switch model.connection {
        case .idle:
            if model.canConnect {
                HStack {
                    Spacer()
                    Button("Connect") { model.connect() }
                        .accessibilityIdentifier("ConnectButton")
                }
            }
        case .connecting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(Self.saying(.connecting))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("ConnectionStatus")
        case .connected:
            Label(Self.saying(model.connection), systemImage: "checkmark.circle.fill")
                .accessibilityIdentifier("ConnectionStatus")
        case .failed:
            LabeledContent {
                Button("Try Again") { model.connect() }
                    .disabled(!model.canConnect)
                    .accessibilityIdentifier("TryAgainButton")
            } label: {
                ProblemLabel(Self.saying(model.connection))
                    .accessibilityIdentifier("ConnectionStatus")
            }
        }
    }

    /// Where connecting stands, in words.
    private static func saying(_ connection: KeySetupModel.Connection) -> String {
        switch connection {
        case .idle: ""
        case .connecting: "Connecting…"
        case .connected(let count): "Connected. \(count) \(count == 1 ? "model" : "models") available."
        case .failed(let problem): problem
        }
    }
}

/// The Edit sheet for a provider's key: its end and when it was added, how the connection stands with Check Again, the
/// model for each task and whether to use the provider by default, which change at once, and Replace Key… and Remove
/// Key…. It closes once the key is removed, here or elsewhere.
struct EditAPIKeySheet: View {
    let model: KeyEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var replacing: KeySetupModel?
    @State private var confirmsRemoval = false

    var body: some View {
        VStack(spacing: 0) {
            Text("\(model.provider.displayName) API Key")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 16)
            Form {
                Section {
                    LabeledContent("API Key") {
                        VStack(alignment: .trailing) {
                            Text(model.key ?? "")
                            if let added = model.added {
                                Text(added).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spokenKey)
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("EditedAPIKey")
                    let status = model.status
                    LabeledContent {
                        Button("Check Again") { Task { await model.checkAgain() } }
                            .disabled(!model.canCheckAgain)
                            .accessibilityIdentifier("CheckAgainButton")
                    } label: {
                        // Kept current each minute while it shows.
                        TimelineView(.everyMinute) { _ in
                            Text(model.status.summary)
                        }
                        .accessibilityIdentifier("EditedKeyStatus")
                        // A connected key's summary says what it listed; otherwise the list kept is said apart.
                        if status.kind != .connected, status.models != nil {
                            TimelineView(.everyMinute) { _ in
                                Text(model.status.models ?? "")
                            }
                        }
                    }
                    if let problem = status.problem {
                        Text(problem)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("EditedKeyProblem")
                    }
                }
                Section {
                    menuRow(.translate, titled: "Translation")
                    menuRow(.extractText, titled: "Text Recognition")
                    defaultToggle(.translate, named: "translation")
                    defaultToggle(.extractText, named: "text recognition")
                } header: {
                    Text("Models")
                } footer: {
                    Text(sentWhenAsked)
                        .foregroundStyle(.secondary)
                }
                .disabled(model.isRemoving)
                Section {
                    HStack {
                        Button("Replace Key…") { replacing = model.beginReplacing() }
                            .disabled(!model.canChange)
                            .accessibilityIdentifier("ReplaceKeyButton")
                        Button("Remove Key…") { confirmsRemoval = true }
                            .disabled(!model.canChange)
                            .accessibilityIdentifier("RemoveKeyButton")
                        if model.isRemoving {
                            ProgressView().controlSize(.small)
                            Text("Removing…")
                        }
                    }
                    if let problem = model.removeProblem {
                        ProblemLabel(problem)
                            .accessibilityIdentifier("RemoveProblem")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("EditAPIKeyDoneButton")
            }
            .padding(16)
        }
        .frame(minWidth: 480, idealWidth: 480, minHeight: 380, idealHeight: 540)
        // Escape closes the sheet as Done does, whatever has focus: what it changes has taken effect. In the background
        // the button takes no room; hidden, it can't be seen, reached by VoiceOver or focused.
        .background {
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .hidden()
        }
        .sheet(item: $replacing) { AddAPIKeySheet(model: $0) }
        .confirmationDialog(model.removalTitle, isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) {
                Task { if await model.remove() { dismiss() } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.removalMessage)
        }
        .onChange(of: model.key == nil) { _, removed in
            if removed { dismiss() }
        }
        .onChange(of: model.removeProblem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
    }

    /// The key as VoiceOver says it: its end, letter by letter, and when it was added.
    private var spokenKey: Text {
        guard let key = model.key else { return Text("No API key") }
        let end = String(key.dropFirst("••••".count))
        let added = model.added.map { ", \($0)" } ?? ""
        guard !end.isEmpty else { return Text("API key, end not shown\(added)") }
        return Text("API key ending in \(Text(end).speechSpellsOutCharacters())\(added)")
    }

    /// A task's model, and when the one chosen can no longer be used, that another is to be chosen.
    @ViewBuilder private func menuRow(_ task: DerivedTextOperation, titled title: String) -> some View {
        let menu = model.menu(for: task)
        let selection = model.model(for: task)
        LabeledContent(title) {
            ModelMenuButton(menu: menu, selection: selection,
                            identifier: "EditAPIKeyModelMenu-\(task.rawValue)") { model.choose($0, for: task) }
        }
        if let selection, menu.item(for: selection)?.isEnabled == false {
            Text("Choose another model for \(title.lowercased()).")
                .foregroundStyle(.secondary)
        }
    }

    /// Whether `task` uses the provider by default, which a person can always turn off but turns on only once a model
    /// the menu offers is chosen for it; until one is chosen, that is said.
    @ViewBuilder private func defaultToggle(_ task: DerivedTextOperation, named name: String) -> some View {
        let blocked = !model.isDefault(for: task) && !model.canBeDefault(for: task)
        Toggle("Use \(model.provider.displayName) for \(name) by default",
               isOn: Binding(get: { model.isDefault(for: task) }, set: { model.setDefault($0, for: task) }))
            .disabled(blocked)
            .accessibilityIdentifier("EditAPIKeyDefaultToggle-\(task.rawValue)")
        if blocked, model.model(for: task) == nil {
            Text("Choose a model for \(name) first.")
                .foregroundStyle(.secondary)
        }
    }
}

/// The model a task uses, chosen from its menu: the one recommended first, then every model by series under All Models,
/// and a choice the menu no longer offers, which names the button but can't be chosen again. VoiceOver names it as its
/// row names the task, with the model chosen as its value; `identifier` tells it apart for UI tests.
struct ModelMenuButton: View {
    let menu: ModelMenu?
    let selection: String?
    let identifier: String
    let choose: (String) -> Void

    var body: some View {
        Menu {
            if let menu {
                if let recommended = menu.recommended { item(recommended) }
                if !menu.series.isEmpty {
                    if menu.recommended != nil { Divider() }
                    Menu("All Models") {
                        ForEach(menu.series, id: \.name) { series in
                            Section(series.name) {
                                ForEach(series.items) { item($0) }
                            }
                        }
                    }
                }
                if let missing = menu.missingChoice {
                    Divider()
                    item(missing)
                }
            }
        } label: {
            Text(title)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 260, alignment: .trailing)
        }
        .fixedSize()
        .disabled(isEmpty)
        .accessibilityValue(title)
        .accessibilityIdentifier(identifier)
    }

    /// What the button names: the model chosen, as the menu shows it, or that none is.
    private var title: String {
        guard let selection else { return "Choose a Model" }
        return menu?.item(for: selection)?.title ?? selection
    }

    /// Whether the menu has nothing in it, as before a key's models are listed when none is chosen.
    private var isEmpty: Bool {
        guard let menu else { return true }
        return menu.recommended == nil && menu.series.isEmpty && menu.missingChoice == nil
    }

    private func item(_ item: ModelMenu.Item) -> some View {
        Toggle(item.title, isOn: Binding(get: { selection == item.id }, set: { chosen in
            if chosen { choose(item.id) }
        }))
        .disabled(!item.isEnabled)
        .help(item.help ?? "")
    }
}

/// A task's Engine row once there is a choice: a menu of this Mac and each provider with a key, which VoiceOver names
/// as the task's engine, and, for a cloud model, what quick access and the library send it.
struct EngineMenu: View {
    let task: DerivedTextOperation
    /// How VoiceOver names the menu: "Translation engine".
    let spokenName: String
    let content: CloudModelsSettings.EngineMenuContent
    let choose: (EngineChoice) -> Void

    var body: some View {
        LabeledContent {
            Menu {
                ForEach(content.options) { option in
                    let isCurrent = option.choice == content.current.choice
                    Toggle(option.title, isOn: Binding(get: { isCurrent }, set: { chosen in
                        if chosen { choose(option.choice) }
                    }))
                    .disabled(!option.isEnabled)
                    .help(option.help ?? "")
                }
            } label: {
                Text(content.current.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 320, alignment: .trailing)
            }
            .fixedSize()
            .accessibilityValue(content.current.title)
            .accessibilityIdentifier("EngineMenu-\(task.rawValue)")
        } label: {
            Text("Engine")
                .accessibilityLabel(spokenName)
        }
        if case .cloud = content.current.choice {
            Text(sentNote)
                .foregroundStyle(.secondary)
        }
    }

    /// What quick access and the library send the task's cloud model: the images to read, or the text to translate, or
    /// the image itself where a cloud model reads the text in images too and the translation's model reads images.
    private var sentNote: String {
        let what = switch task {
        case .extractText: "the images you ask them to read to this model."
        case .translate: "the text you ask them to translate to this model, or the image itself when a cloud model "
            + "also reads the text in images."
        }
        return "Quick access and the library send \(what) What Keeptide does on its own stays on this Mac."
    }
}

/// What went wrong, said in place: a warning sign and the words.
struct ProblemLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        }
    }
}
