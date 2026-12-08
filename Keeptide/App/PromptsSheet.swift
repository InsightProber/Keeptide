import SwiftUI

/// The Prompts sheet, which Prompts… opens: a prompt for translation and one for text recognition, each with what
/// Keeptide fills in it and the line it adds after it, what a person should know of it as they write, and Restore
/// Default; then Show Example Request…, Cancel and Done, which keeps the prompts that changed. Return makes a new line
/// in a prompt, so Done is ⌘Return.
struct PromptsSheet: View {
    @Bindable var model: PromptsEditor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text("Prompts")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 16)
            Form {
                Section {
                    Text("""
                        Cloud models are given these prompts with what quick access and the library send them. \
                        Translation and text recognition on this Mac don't use prompts.
                        """)
                        .foregroundStyle(.secondary)
                }
                prompt(.translation, titled: "Translation", fills: "{source_language} and {target_language}")
                prompt(.textRecognition, titled: "Text Recognition", fills: "{preferred_languages}")
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Show Example Request…") { model.showsExample = true }
                    .accessibilityIdentifier("ShowExampleRequestButton")
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("PromptsCancelButton")
                Button("Done") {
                    if (try? model.save()) != nil { dismiss() }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .help("Keeps the prompts that changed (⌘Return).")
                .disabled(!model.canSave)
                .accessibilityIdentifier("PromptsDoneButton")
            }
            .padding(16)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 600)
        .sheet(isPresented: $model.showsExample) { PromptExampleSheet(model: model) }
    }

    /// `task`'s prompt as written, with what Keeptide fills in it, `fills`, and the line it adds, what to know of it,
    /// and Restore Default.
    @ViewBuilder private func prompt(_ task: PromptTask, titled title: String, fills: String) -> some View {
        let name = Self.name(task)
        Section {
            TextEditor(text: Binding(get: { model.drafts[task] ?? "" }, set: { model.drafts[task] = $0 }))
                .font(.body)
                .frame(minHeight: 96)
                // A placeholder, a format such as %@ or a model's name is kept as typed.
                .autocorrectionDisabled()
                .accessibilityLabel("\(title.prefix(1))\(title.dropFirst().lowercased()) prompt")
                .accessibilityIdentifier("\(title.replacingOccurrences(of: " ", with: ""))Prompt")
            if (model.drafts[task] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("A blank prompt uses the default.")
                    .foregroundStyle(.secondary)
            }
            Text("Keeptide fills \(fills), then adds: “\(task.guardrail)”")
                .foregroundStyle(.secondary)
            ForEach(model.problems(for: task), id: \.message) { problem in
                if problem == .tooLong {
                    ProblemLabel(problem.message)
                } else {
                    Label(problem.message, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Restore Default") { model.restoreDefault(for: task) }
                    .disabled(!model.canRestoreDefault(for: task))
                    .accessibilityIdentifier("RestoreDefault-\(name)")
            }
        } header: {
            Text(title)
        }
    }

    /// A task as its identifiers name it.
    static func name(_ task: PromptTask) -> String {
        switch task {
        case .translation: "translation"
        case .textRecognition: "textRecognition"
        }
    }
}

/// What a request made with the prompts as written would say, with made-up content: for each task, where it goes, the
/// model and how it is asked there or why nothing would be sent, the instructions, and the clip, sent as a message of
/// its own; and, where an image is read and translated in one request, that request. Nothing is sent from here.
struct PromptExampleSheet: View {
    let model: PromptsEditor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text("Example Request")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 16)
            Form {
                Section {
                    Text("""
                        What Keeptide would send the cloud model chosen for each task, with these prompts and a \
                        made-up clip: the model and how it is asked, the instructions, then the clip as a message of \
                        its own. Nothing is sent from here.
                        """)
                        .foregroundStyle(.secondary)
                }
                example(model.example(for: .translation), titled: "Translation")
                example(model.example(for: .textRecognition), titled: "Text Recognition")
                if let imageTranslation = model.imageTranslationExample {
                    example(imageTranslation, titled: "Translation of the Text in an Image",
                            note: "Used to translate an image whose text hasn't been read: the model chosen for "
                                + "translation reads the image and translates its text in one request.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("ExampleRequestDoneButton")
            }
            .padding(16)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 440, idealHeight: 600)
        // Escape closes it as Done does, whatever has focus. In the background the button takes no room; hidden, it
        // can't be seen, reached by VoiceOver or focused.
        .background {
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .hidden()
        }
    }

    /// A task's example: where its request goes, and how the model is asked there, or why nothing is sent, then the
    /// instructions and the message, after `note` where there is one.
    @ViewBuilder private func example(_ example: PromptsEditor.Example, titled title: String,
                                      note: String? = nil) -> some View {
        Section {
            if let note {
                Text(note).foregroundStyle(.secondary)
            }
            switch example.destination {
            case .model(let sentTo):
                LabeledContent("Model", value: Self.title(of: sentTo))
                LabeledContent("Output limit",
                               value: sentTo.maxOutputTokens.formatted(.number.locale(Locale(identifier: "en_US")))
                                   + " tokens")
                // A setting the request leaves to the model isn't sent, and isn't shown.
                if let thinking = sentTo.thinking {
                    LabeledContent("Thinking", value: Self.words(for: thinking))
                }
                if let effort = sentTo.effort {
                    LabeledContent("Effort", value: Self.words(for: effort))
                }
            case .onThisMac:
                Text("Done on this Mac, which uses no prompt and sends nothing. A cloud model chosen for it would be "
                     + "given these instructions.")
                    .foregroundStyle(.secondary)
            case .unavailable(let reason):
                Text("A request can't go to the cloud provider chosen for this now, so nothing would be sent. "
                     + reason)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Instructions")
                    .font(.subheadline.weight(.semibold))
                Text(example.instructions)
                    .textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Message")
                    .font(.subheadline.weight(.semibold))
                Text(example.message)
                    .textSelection(.enabled)
            }
        } header: {
            Text(title)
        }
    }

    /// A model as the example names it: by its name, then its identifier where that is another.
    static func title(of model: PromptsEditor.Example.Model) -> String {
        model.id == model.name ? model.name : "\(model.name) (\(model.id))"
    }

    /// How a request asks a model to think, as the example says it.
    static func words(for thinking: ModelRequest.Thinking) -> String {
        switch thinking {
        case .adaptive: "As the model needs"
        case .disabled, .betweenTools: "Off"
        }
    }

    /// How hard a request asks a model to work, as the example says it.
    static func words(for effort: ModelRequest.Effort) -> String {
        switch effort {
        case .noReasoning: "No reasoning"
        case .minimal: "Minimal"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "Extra high"
        case .max: "Maximum"
        }
    }
}
