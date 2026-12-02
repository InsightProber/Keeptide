import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class TemplateUseCoordinator {
    enum Phase: Equatable {
        case idle
        case loading
        case filling
        case confirming(CommandReview)
        case finished(PasteOutcome)
        case failed(String)
    }

    private let library: LibraryService
    private let paste: PasteService
    private var snapshot: PromptTemplateSnapshot?
    private var pasteSession: PasteSession?
    private var delivery: PasteDelivery = .copy
    private var dismiss: (@MainActor () -> Void)?
    private var completion: (@MainActor (PasteOutcome?) -> Void)?
    private var useID = UUID()
    private var requestGeneration: UInt64?
    private var isSubmitting = false

    private(set) var phase: Phase = .idle
    private(set) var fields: [PromptTemplateField] = []
    private(set) var values: [String: String] = [:]
    private(set) var preview = ""
    private(set) var validationMessage: String?
    var requestedDelivery: PasteDelivery { delivery }

    init(library: LibraryService, paste: PasteService) {
        self.library = library
        self.paste = paste
    }

    func begin(
        ref: ContentRef,
        expecting identity: StoreIdentity,
        memoFingerprint: Data? = nil,
        session: PasteSession,
        delivery: PasteDelivery,
        dismiss: (@MainActor () -> Void)? = nil,
        completion: (@MainActor (PasteOutcome?) -> Void)? = nil
    ) async {
        cancel(notifying: true)
        let useID = UUID()
        self.useID = useID
        self.pasteSession = session
        self.delivery = delivery
        self.dismiss = dismiss
        self.completion = completion
        phase = .loading
        do {
            guard let snapshot = try await library.readTemplate(
                ref, expecting: identity, memoFingerprint: memoFingerprint
            ) else {
                guard self.useID == useID else { return }
                fail("This snippet is no longer a prompt template. Reopen it to use the current version.")
                return
            }
            guard self.useID == useID else { return }
            self.snapshot = snapshot
            fields = snapshot.template.fields
            values = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, "") })
            preview = (try? snapshot.template.render(values: values)) ?? snapshot.source
            validationMessage = nil
            phase = .filling
            if fields.isEmpty { await submit() }
        } catch is PromptTemplateDiagnostics {
            guard self.useID == useID else { return }
            fail("Fix the highlighted template fields before using this template, then reopen it.")
        } catch {
            guard self.useID == useID else { return }
            fail("This prompt template changed. Reopen it to use the current version.")
        }
    }

    func setValue(_ value: String, for field: String) {
        guard phase == .filling, values[field] != nil else { return }
        values[field] = value
        validationMessage = nil
        if let template = snapshot?.template {
            preview = (try? template.render(values: values)) ?? template.source
        }
    }

    func submit(delivery requestedDelivery: PasteDelivery? = nil,
                confirmation: CommandConfirmation? = nil) async {
        guard let snapshot, let pasteSession else { return }
        guard !isSubmitting else { return }
        isSubmitting = true
        let useID = useID
        defer { if self.useID == useID { isSubmitting = false } }
        if let requestedDelivery { delivery = requestedDelivery }
        let text: String
        do {
            text = try snapshot.template.render(values: values)
        } catch PromptTemplateRenderError.missingRequiredValue(let field) {
            validationMessage = "Fill in \(field) before continuing."
            return
        } catch {
            phase = .failed("This prompt template cannot be expanded.")
            return
        }
        preview = text
        let generation: UInt64
        if confirmation != nil {
            guard let requestGeneration else { return }
            generation = requestGeneration
        } else {
            generation = pasteSession.advanceQueryGeneration()
            requestGeneration = generation
        }
        let template = TemplatePaste(
            useID: useID, source: snapshot.ref, memoFingerprint: snapshot.memoFingerprint,
            values: values, text: text, textDigest: ContentDigest.sha256(Data(text.utf8))
        )
        let outcome = await paste.execute(PasteRequest(
            ref: snapshot.ref, queryGeneration: generation, mode: .plainText, session: pasteSession,
            delivery: delivery, dismiss: dismiss, confirmation: confirmation, template: template
        ))
        guard self.useID == useID else { return }
        switch outcome {
        case .needsConfirmation(let review):
            phase = .confirming(review)
        default:
            requestGeneration = nil
            phase = .finished(outcome)
            let completion = completion
            discardSecrets()
            completion?(outcome)
        }
    }

    func confirm() async {
        guard case .confirming(let review) = phase else { return }
        await submit(confirmation: review.confirmation)
    }

    func cancel() {
        cancel(notifying: true)
    }

    private func cancel(notifying: Bool) {
        pasteSession?.advanceQueryGeneration()
        let completion = notifying ? completion : nil
        discardSecrets()
        phase = .idle
        completion?(nil)
    }

    private func discardSecrets() {
        values.removeAll(keepingCapacity: false)
        preview = ""
        fields = []
        snapshot = nil
        pasteSession = nil
        dismiss = nil
        completion = nil
        validationMessage = nil
        requestGeneration = nil
        isSubmitting = false
        useID = UUID()
    }

    private func fail(_ message: String) {
        let completion = completion
        discardSecrets()
        phase = .failed(message)
        completion?(nil)
    }
}

struct PromptTemplateForm: View {
    @Bindable var coordinator: TemplateUseCoordinator
    @State private var focusedField: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Fill Prompt Template")
                .font(.title2.bold())
            if case .failed(let message) = coordinator.phase {
                Text(message)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("PromptTemplateFailure")
            } else if case .confirming(let review) = coordinator.phase {
                Text("Review Terminal Paste")
                    .font(.headline)
                Text(review.command.visibleText)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(coordinator.fields, id: \.name) { field in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(field.name)
                            .font(.headline)
                        TemplateValueEditor(
                            fieldName: field.name,
                            text: coordinator.values[field.name] ?? "",
                            isFocused: focusedField == field.name,
                            onChange: { coordinator.setValue($0, for: field.name) },
                            onTab: { moveFocus(from: field.name, backwards: $0) },
                            onSubmit: { Task { await coordinator.submit() } },
                            onFocus: { focusedField = field.name }
                        )
                        .frame(minHeight: 68)
                        .accessibilityLabel(field.name)
                        .accessibilityIdentifier("PromptTemplateField.\(field.name)")
                    }
                }
            }
            if let validationMessage = coordinator.validationMessage {
                Text(validationMessage)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("PromptTemplateValidation")
            }
            if case .failed = coordinator.phase {
                EmptyView()
            } else {
                GroupBox("Preview") {
                    ScrollView {
                        Text(coordinator.preview)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 80, maxHeight: 180)
                }
            }
            HStack {
                if case .failed = coordinator.phase {
                    EmptyView()
                } else {
                    Button("Cancel", role: .cancel) { coordinator.cancel() }
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                if case .failed = coordinator.phase {
                    Button("Close") { coordinator.cancel() }
                        .keyboardShortcut(.cancelAction)
                } else if case .confirming = coordinator.phase {
                    Button(TemplateFormPolicy.primaryTitle(delivery: coordinator.requestedDelivery)) {
                        Task { await coordinator.confirm() }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                } else {
                    if TemplateFormPolicy.showsSecondaryCopy(delivery: coordinator.requestedDelivery) {
                        Button("Copy") { Task { await coordinator.submit(delivery: .copy) } }
                    }
                    Button(TemplateFormPolicy.primaryTitle(delivery: coordinator.requestedDelivery)) {
                        Task { await coordinator.submit() }
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 580, minHeight: 340)
        .onAppear { focusedField = coordinator.fields.first?.name }
        .onChange(of: coordinator.fields) { _, fields in
            if focusedField == nil { focusedField = fields.first?.name }
        }
    }

    private func moveFocus(from name: String, backwards: Bool) {
        guard let index = coordinator.fields.firstIndex(where: { $0.name == name }),
              !coordinator.fields.isEmpty else { return }
        let offset = backwards ? coordinator.fields.count - 1 : 1
        focusedField = coordinator.fields[(index + offset) % coordinator.fields.count].name
    }
}

enum TemplateFormPolicy {
    static func primaryTitle(delivery: PasteDelivery) -> String {
        delivery == .paste ? "Paste" : "Copy"
    }

    static func showsSecondaryCopy(delivery: PasteDelivery) -> Bool { delivery == .paste }
}

private struct TemplateValueEditor: NSViewRepresentable {
    let fieldName: String
    let text: String
    let isFocused: Bool
    let onChange: @MainActor (String) -> Void
    let onTab: @MainActor (Bool) -> Void
    let onSubmit: @MainActor () -> Void
    let onFocus: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange, onTab: onTab, onSubmit: onSubmit, onFocus: onFocus)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let editor = TemplateFieldTextView()
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.font = .preferredFont(forTextStyle: .body)
        editor.delegate = context.coordinator
        editor.onCommandReturn = { [weak coordinator = context.coordinator] in coordinator?.onSubmit() }
        editor.setAccessibilityIdentifier("PromptTemplateField.\(fieldName)")
        editor.string = text
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.setAccessibilityIdentifier("PromptTemplateField.\(fieldName)")
        if !editor.hasMarkedText(), editor.string != text { editor.string = text }
        if isFocused, !context.coordinator.wasFocused, editor.window?.firstResponder !== editor {
            DispatchQueue.main.async { editor.window?.makeFirstResponder(editor) }
        }
        context.coordinator.wasFocused = isFocused
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let onChange: @MainActor (String) -> Void
        let onTab: @MainActor (Bool) -> Void
        let onSubmit: @MainActor () -> Void
        let onFocus: @MainActor () -> Void
        var wasFocused = false

        init(onChange: @escaping @MainActor (String) -> Void,
             onTab: @escaping @MainActor (Bool) -> Void,
             onSubmit: @escaping @MainActor () -> Void,
             onFocus: @escaping @MainActor () -> Void) {
            self.onChange = onChange
            self.onTab = onTab
            self.onSubmit = onSubmit
            self.onFocus = onFocus
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            onChange(editor.string)
        }

        func textDidBeginEditing(_ notification: Notification) { onFocus() }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.insertTab(_:)):
                onTab(false)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                onTab(true)
                return true
            default:
                return false
            }
        }
    }
}

@MainActor
private final class TemplateFieldTextView: NSTextView {
    var onCommandReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, (event.keyCode == 36 || event.keyCode == 76), !hasMarkedText() {
            onCommandReturn?()
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class PromptTemplateWindowController: NSWindowController, NSWindowDelegate {
    private var coordinator: TemplateUseCoordinator?

    func show(_ coordinator: TemplateUseCoordinator) {
        self.coordinator?.cancel()
        self.coordinator = coordinator
        let hosting = NSHostingController(rootView: PromptTemplateForm(coordinator: coordinator))
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 430),
                             styleMask: [.titled, .closable, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.title = "Fill Prompt Template"
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = false
        window.hidesOnDeactivate = false
        window.delegate = self
        window.center()
        self.window = window
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        follow(coordinator)
    }

    override func close() {
        coordinator?.cancel()
        coordinator = nil
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let coordinator else { return }
        self.coordinator = nil
        coordinator.cancel()
    }

    private func follow(_ coordinator: TemplateUseCoordinator) {
        withObservationTracking {
            _ = coordinator.phase
        } onChange: { [weak self, weak coordinator] in
            Task { @MainActor in
                guard let self, let coordinator, self.coordinator === coordinator else { return }
                switch coordinator.phase {
                case .finished, .idle:
                    self.coordinator = nil
                    self.window?.close()
                default:
                    self.follow(coordinator)
                }
            }
        }
    }
}
