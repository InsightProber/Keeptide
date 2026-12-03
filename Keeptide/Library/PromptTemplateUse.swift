import AppKit
import Observation
import SwiftUI

enum TemplateUseScope: Equatable, Sendable {
    case independent
    case pasteQueue(useID: UUID)
}

enum TemplateReturnPolicy {
    static func isDown(external: Bool?, presentation: Bool?) -> Bool {
        external == true || presentation == true || (external == nil && presentation == nil)
    }
}

struct TemplateWindowPlacement {
    static func resizedFrame(
        from currentFrame: NSRect,
        to newSize: NSSize,
        among visibleFrames: [NSRect]
    ) -> NSRect {
        let proposed = NSRect(
            x: currentFrame.minX,
            y: currentFrame.maxY - newSize.height,
            width: newSize.width,
            height: newSize.height
        )
        guard let visible = QueueWindowPlacement.visibleFrame(
            for: currentFrame, among: visibleFrames
        ) else {
            return proposed
        }
        return QueueWindowPlacement.fitted(proposed, to: visible)
    }
}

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
    private var returnIsDown: (@MainActor () -> Bool?)?
    private var dismiss: (@MainActor () -> Void)?
    private var completion: (@MainActor (PasteOutcome?) -> Void)?
    private var scope: TemplateUseScope = .independent
    private var useID = UUID()
    private var authorization = TemplateUseAuthorization()
    private var expectedGeneration: UInt64?
    private var requestGeneration: UInt64?
    private var isSubmitting = false

    private(set) var phase: Phase = .idle
    private(set) var fields: [PromptTemplateField] = []
    private(set) var values: [String: String] = [:]
    private(set) var preview = ""
    private(set) var previewFieldRanges: [NSRange] = []
    private(set) var templateTitle = ""
    private(set) var validationMessage: String?
    private(set) var isPreviewExpanded = false
    @ObservationIgnored var prepareForDelivery: (@MainActor () -> Void)?
    @ObservationIgnored var presentationReturnIsDown: (@MainActor () -> Bool)?
    var requestedDelivery: PasteDelivery { delivery }
    var formPresentation: TemplateFormPresentation { TemplateFormPolicy.presentation(for: scope) }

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
        scope: TemplateUseScope = .independent,
        expectedGeneration: UInt64? = nil,
        returnIsDown: (@MainActor () -> Bool?)? = nil,
        dismiss: (@MainActor () -> Void)? = nil,
        completion: (@MainActor (PasteOutcome?) -> Void)? = nil
    ) async {
        cancel(notifying: true)
        let useID = UUID()
        self.useID = useID
        authorization = TemplateUseAuthorization()
        self.pasteSession = session
        self.delivery = delivery
        self.scope = scope
        self.expectedGeneration = expectedGeneration
        self.returnIsDown = returnIsDown
        self.dismiss = dismiss
        self.completion = completion
        phase = .loading
        do {
            guard expectedGeneration.map(session.accepts) ?? true else {
                fail("This prompt template request is no longer current. Reopen it to continue.")
                return
            }
            guard let snapshot = try await library.readTemplate(
                ref, expecting: identity, memoFingerprint: memoFingerprint
            ) else {
                guard self.useID == useID else { return }
                fail("This snippet is no longer a prompt template. Reopen it to use the current version.")
                return
            }
            guard self.useID == useID else { return }
            guard expectedGeneration.map(session.accepts) ?? true else {
                fail("This prompt template request is no longer current. Reopen it to continue.")
                return
            }
            self.snapshot = snapshot
            templateTitle = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
            fields = snapshot.template.fields
            values = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, "") })
            updatePreview(using: snapshot.template)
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
            updatePreview(using: template)
        }
    }

    func occurrenceCount(for field: PromptTemplateField) -> Int {
        snapshot?.template.occurrenceCount(of: field.name) ?? 0
    }

    func togglePreview() {
        guard phase == .filling else { return }
        isPreviewExpanded.toggle()
    }

    func submit(delivery requestedDelivery: PasteDelivery? = nil,
                confirmation: CommandConfirmation? = nil) async {
        guard let snapshot, let pasteSession else { return }
        guard expectedGeneration.map(pasteSession.accepts) ?? true else {
            fail("This prompt template request is no longer current. Reopen it to continue.")
            return
        }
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
        previewFieldRanges = snapshot.template.preview(values: values).fieldRanges
        let generation: UInt64
        if confirmation != nil {
            guard let requestGeneration else { return }
            generation = requestGeneration
        } else if let expectedGeneration {
            generation = expectedGeneration
            requestGeneration = generation
        } else {
            generation = pasteSession.advanceQueryGeneration()
            requestGeneration = generation
        }
        let template = TemplatePaste(
            authorization: authorization, source: snapshot.ref, memoFingerprint: snapshot.memoFingerprint,
            values: values, text: text, textDigest: ContentDigest.sha256(Data(text.utf8))
        )
        let dismiss = self.dismiss
        let prepareForDelivery = self.prepareForDelivery
        let externalReturnIsDown = self.returnIsDown
        let presentationReturnIsDown = self.presentationReturnIsDown
        let deliveryDismiss: (@MainActor () -> Void)? = if delivery == .paste {
            {
                prepareForDelivery?()
                dismiss?()
            }
        } else {
            dismiss
        }
        let terminalReturnIsDown: (@MainActor () -> Bool)? = if delivery == .paste,
                                                                  pasteSession.target?.isTerminal == true {
            {
                TemplateReturnPolicy.isDown(
                    external: externalReturnIsDown?(), presentation: presentationReturnIsDown?()
                )
            }
        } else {
            nil
        }
        let outcome = await paste.execute(PasteRequest(
            ref: snapshot.ref, queryGeneration: generation, mode: .plainText, session: pasteSession,
            delivery: delivery, dismiss: deliveryDismiss, returnIsDown: terminalReturnIsDown,
            confirmation: confirmation, template: template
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

    @discardableResult
    func cancel(scope: TemplateUseScope) -> Bool {
        guard self.scope == scope else { return false }
        cancel(notifying: true)
        return true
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
        previewFieldRanges = []
        templateTitle = ""
        fields = []
        snapshot = nil
        pasteSession = nil
        dismiss = nil
        completion = nil
        scope = .independent
        expectedGeneration = nil
        returnIsDown = nil
        prepareForDelivery = nil
        presentationReturnIsDown = nil
        validationMessage = nil
        isPreviewExpanded = false
        requestGeneration = nil
        isSubmitting = false
        useID = UUID()
        authorization = TemplateUseAuthorization()
    }

    private func updatePreview(using template: PromptTemplate) {
        let result = template.preview(values: values)
        preview = result.text
        previewFieldRanges = result.fieldRanges
    }

    private func fail(_ message: String) {
        let completion = completion
        let scope = scope
        let prepareForDelivery = prepareForDelivery
        let presentationReturnIsDown = presentationReturnIsDown
        discardSecrets()
        self.completion = completion
        self.scope = scope
        self.prepareForDelivery = prepareForDelivery
        self.presentationReturnIsDown = presentationReturnIsDown
        phase = .failed(message)
    }
}

struct PromptTemplateForm: View {
    @Bindable var coordinator: TemplateUseCoordinator
    var showsHeader = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focusedField: String?

    var body: some View {
        Group {
            switch coordinator.phase {
            case .failed(let message): failure(message)
            case .confirming(let review): terminalReview(review)
            default: fillingForm
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PromptTemplateForm")
        .onAppear { focusedField = coordinator.fields.first?.name }
        .onChange(of: coordinator.fields) { _, fields in
            if !fields.contains(where: { $0.name == focusedField }) {
                focusedField = fields.first?.name
            }
        }
    }

    private var fillingForm: some View {
        VStack(spacing: 0) {
            if showsHeader {
                formHeader
                Divider()
            }
            fieldsPane
            if coordinator.isPreviewExpanded {
                Divider()
                previewPane
                    .frame(height: 112)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            Divider()
            formFooter
        }
        .frame(width: formSize.width, height: formSize.height)
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: coordinator.isPreviewExpanded)
    }

    private var formHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "curlybraces")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.purple)
                .accessibilityHidden(true)
            Text(formTitle)
                .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(formTitle)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel(formTitle)
            Spacer(minLength: 12)
        }
        .padding(.leading, 20)
        .padding(.trailing, 20)
        .padding(.vertical, 12)
    }

    private var formTitle: String {
        guard !coordinator.templateTitle.isEmpty else {
            return WorkflowText.value("Fill Prompt Template", "填写 Prompt 模板")
        }
        return WorkflowText.value(
            "Fill “\(coordinator.templateTitle)”",
            "填写「\(coordinator.templateTitle)」"
        )
    }

    private var fieldsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(coordinator.fields, id: \.name) { field in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(field.name)
                                        .font(.headline)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(field.name)
                                        .accessibilityLabel(field.name)
                                    Spacer(minLength: 8)
                                    let count = coordinator.occurrenceCount(for: field)
                                    if count > 1 {
                                        Text(WorkflowText.value(
                                            "Appears \(count) times in the template",
                                            "正文中出现 \(count) 次"
                                        ))
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.purple)
                                        .lineLimit(1)
                                    }
                                }
                                TemplateValueEditor(
                                    fieldName: field.name,
                                    text: coordinator.values[field.name] ?? "",
                                    isFocused: focusedField == field.name,
                                    onChange: { coordinator.setValue($0, for: field.name) },
                                    onTab: { moveFocus(from: field.name, backwards: $0) },
                                    onSubmit: { Task { await coordinator.submit() } },
                                    onFocus: { focusedField = field.name }
                                )
                                .frame(height: editorHeight(for: field))
                                .background(
                                    Color(nsColor: .textBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(
                                            focusedField == field.name
                                                ? Color(nsColor: .keyboardFocusIndicatorColor)
                                                : Color(nsColor: .separatorColor),
                                            lineWidth: focusedField == field.name ? 2 : 1
                                        )
                                }
                                .accessibilityLabel(field.name)
                                .accessibilityIdentifier("PromptTemplateField.\(field.name)")
                            }
                            .id(field.name)
                        }
                    }
                }
                .onChange(of: focusedField) { _, field in
                    guard let field else { return }
                    if reduceMotion {
                        proxy.scrollTo(field, anchor: .center)
                    } else {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(field, anchor: .center)
                        }
                    }
                }
            }
            .frame(maxHeight: fieldListHeight)
            if let validationMessage = coordinator.validationMessage {
                Label(
                    TemplateFormPolicy.validationSummary(validationMessage),
                    systemImage: "exclamationmark.circle.fill"
                )
                    .font(.callout)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(validationMessage)
                    .accessibilityLabel(validationMessage)
                    .accessibilityIdentifier("PromptTemplateValidation")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func editorHeight(for field: PromptTemplateField) -> CGFloat {
        let value = coordinator.values[field.name] ?? ""
        let lineCount = max(1, value.split(separator: "\n", omittingEmptySubsequences: false).count)
        return min(90, max(42, CGFloat(lineCount) * 22 + 18))
    }

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            TemplatePreviewText(
                text: coordinator.preview,
                fieldRanges: coordinator.previewFieldRanges,
                accessibilityName: WorkflowText.value("Final content preview", "最终内容预览")
            )
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            }
        }
        .accessibilityIdentifier("PromptTemplateExpandedPreview")
    }

    private var formFooter: some View {
        HStack(spacing: 10) {
            Button {
                coordinator.togglePreview()
            } label: {
                Label(
                    WorkflowText.value("Preview", "预览"),
                    systemImage: coordinator.isPreviewExpanded ? "chevron.down" : "chevron.right"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PromptTemplatePreviewToggle")
            .accessibilityValue(coordinator.isPreviewExpanded
                ? WorkflowText.value("Expanded", "已展开")
                : WorkflowText.value("Collapsed", "已收起"))
            Spacer(minLength: 12)
            Button(WorkflowText.value("Cancel", "取消"), role: .cancel) { coordinator.cancel() }
                .keyboardShortcut(.cancelAction)
            if TemplateFormPolicy.showsSecondaryCopy(delivery: coordinator.requestedDelivery) {
                Button(WorkflowText.value("Copy", "复制")) {
                    Task { await coordinator.submit(delivery: .copy) }
                }
                .accessibilityIdentifier("PromptTemplateCopyAction")
            }
            Button(TemplateFormPolicy.primaryTitle(delivery: coordinator.requestedDelivery)) {
                Task { await coordinator.submit() }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("PromptTemplatePrimaryAction")
            .keyboardShortcut(.return, modifiers: .command)
        }
        .controlSize(.regular)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private var formSize: CGSize {
        TemplateFormPolicy.formSize(
            fieldCount: coordinator.fields.count,
            showsPreview: coordinator.isPreviewExpanded,
            hasValidation: coordinator.validationMessage != nil,
            presentation: coordinator.formPresentation,
            showsHeader: showsHeader
        )
    }

    private var fieldListHeight: CGFloat {
        TemplateFormPolicy.fieldListHeight(fieldCount: coordinator.fields.count)
    }

    private func terminalReview(_ review: CommandReview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "clipboard")
                    .accessibilityHidden(true)
                Text(terminalConfirmTitle)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let targetName = review.targetName {
                    Text(targetName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Text(reviewTitle(review.command))
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(WorkflowText.value(
                    "A terminal may interpret multiline or invisible content as soon as it arrives. Nothing is written or sent until you confirm.",
                    "终端可能在多行或不可见内容到达时立即解释它。确认前，Keeptide 不会写入剪贴板或发送粘贴。"
                ))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if review.isRenewal {
                    Label(
                        WorkflowText.value(
                            "The content or target changed. Review the final text again.",
                            "内容或目标已变化，请重新核对最终文本。"
                        ),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("PromptTemplateReviewNotice")
                }
                PreviewText(
                    text: review.command.visibleText,
                    monospaced: true,
                    accessibilityName: WorkflowText.value("Final terminal text", "最终终端文本"),
                    accessibilityID: "PromptTemplateReviewText",
                    onCommand: { _ in }
                )
                .frame(minHeight: 120)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                }
                Label(
                    TemplateFormPolicy.terminalDeliveryDetail(for: coordinator.requestedDelivery),
                    systemImage: "checkmark"
                )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.blue)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.blue.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                HStack(spacing: 12) {
                    Label(
                        coordinator.requestedDelivery == .paste
                            ? WorkflowText.value("Paste only", "只发送粘贴")
                            : WorkflowText.value("Copy only", "只复制命令"),
                        systemImage: "clipboard"
                    )
                    Spacer()
                    if let targetName = review.targetName {
                        Label(targetName, systemImage: "cursorarrow")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(20)
            Divider()
            HStack(spacing: 10) {
                Spacer()
                Button(WorkflowText.value("Cancel", "取消"), role: .cancel) { coordinator.cancel() }
                    .keyboardShortcut(.cancelAction)
                ReviewKeycap(symbol: "⌘⏎")
                Button(terminalConfirmTitle) { Task { await coordinator.confirm() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("PromptTemplatePrimaryAction")
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 520, idealWidth: 620, minHeight: 430)
        .accessibilityIdentifier("PromptTemplateTerminalReview")
    }

    private func failure(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(WorkflowText.value("Prompt Template Unavailable", "Prompt 模板不可用"),
                  systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(message)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("PromptTemplateFailure")
            HStack {
                Spacer()
                Button(WorkflowText.value("Close", "关闭")) { coordinator.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 420, idealWidth: 500, minHeight: 180)
    }

    private func reviewTitle(_ command: TerminalCommand) -> String {
        let count = TemplateFormPolicy.reviewLineCount(command)
        return count == 1
            ? WorkflowText.value("Review this command", "检查这段命令")
            : WorkflowText.value("Review this \(count)-line text", "检查这段 \(count) 行文本")
    }

    private var terminalConfirmTitle: String {
        coordinator.requestedDelivery == .paste
            ? WorkflowText.value("Confirm Paste into Terminal", "确认粘贴到终端")
            : WorkflowText.value("Confirm Copy Command", "确认复制命令")
    }

    private func moveFocus(from name: String, backwards: Bool) {
        guard let index = coordinator.fields.firstIndex(where: { $0.name == name }),
              !coordinator.fields.isEmpty else { return }
        let offset = backwards ? coordinator.fields.count - 1 : 1
        focusedField = coordinator.fields[(index + offset) % coordinator.fields.count].name
    }
}

enum TemplateFormPresentation: Equatable {
    case expanded
    case queueCompact
}

enum TemplateFormPolicy {
    static func primaryTitle(delivery: PasteDelivery) -> String {
        delivery == .paste ? WorkflowText.value("Paste", "粘贴") : WorkflowText.value("Copy", "复制")
    }

    static func showsSecondaryCopy(delivery: PasteDelivery) -> Bool { delivery == .paste }

    static func presentation(for scope: TemplateUseScope) -> TemplateFormPresentation {
        if case .pasteQueue = scope { return .queueCompact }
        return .expanded
    }

    static func fieldListHeight(fieldCount: Int) -> CGFloat {
        min(286, max(74, CGFloat(max(1, fieldCount)) * 76))
    }

    static func formSize(
        fieldCount: Int,
        showsPreview: Bool,
        hasValidation: Bool = false,
        presentation: TemplateFormPresentation,
        showsHeader: Bool = false
    ) -> CGSize {
        let width: CGFloat = presentation == .queueCompact ? 440 : 480
        let baseHeight: CGFloat = showsHeader ? 126 : 74
        let previewHeight: CGFloat = showsPreview ? 133 : 0
        let validationHeight: CGFloat = hasValidation ? 24 : 0
        return CGSize(
            width: width,
            height: baseHeight + fieldListHeight(fieldCount: fieldCount) + previewHeight + validationHeight
        )
    }

    static func reviewLineCount(_ command: TerminalCommand) -> Int { command.lineCount }

    static func validationSummary(_ message: String, limit: Int = 72) -> String {
        guard message.count > limit else { return message }
        return String(message.prefix(max(1, limit - 1))) + "…"
    }

    static func terminalDeliveryDetail(for delivery: PasteDelivery) -> String {
        delivery == .paste
            ? WorkflowText.value("Sends the paste only — never Return", "只发送粘贴，不发送 Return")
            : WorkflowText.value("Copies the reviewed command — sends no keys", "只复制已核对的命令，不发送按键")
    }
}

/// A selectable native preview. Field substitutions are softly tinted without changing their text, line breaks or
/// UTF-16 ranges, so the preview remains the exact content that copy or paste will use once every field is filled.
private struct TemplatePreviewText: NSViewRepresentable {
    let text: String
    let fieldRanges: [NSRange]
    let accessibilityName: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let editor = NSTextView()
        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = true
        editor.drawsBackground = false
        editor.font = .preferredFont(forTextStyle: .body)
        editor.textContainerInset = NSSize(width: 12, height: 10)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel(accessibilityName)
        editor.setAccessibilityIdentifier("PromptTemplatePreview")
        scroll.documentView = editor
        update(editor)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.setAccessibilityLabel(accessibilityName)
        update(editor)
    }

    private func update(_ editor: NSTextView) {
        let fullRange = NSRange(location: 0, length: text.utf16.count)
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: NSFont.preferredFont(forTextStyle: .body),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        for range in fieldRanges where NSMaxRange(range) <= fullRange.length {
            attributed.addAttributes([
                .backgroundColor: NSColor.systemPurple.withAlphaComponent(0.20),
                .foregroundColor: NSColor.labelColor,
            ], range: range)
        }
        guard editor.attributedString() != attributed else { return }
        editor.textStorage?.setAttributedString(attributed)
    }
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
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        let editor = TemplateFieldTextView()
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.font = .preferredFont(forTextStyle: .body)
        editor.drawsBackground = false
        editor.textContainerInset = NSSize(width: 8, height: 8)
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
    private var submitsOnReturnKeyUp = false

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, (event.keyCode == 36 || event.keyCode == 76), !hasMarkedText() {
            submitsOnReturnKeyUp = true
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if submitsOnReturnKeyUp, (event.keyCode == 36 || event.keyCode == 76) {
            submitsOnReturnKeyUp = false
            onCommandReturn?()
            return
        }
        super.keyUp(with: event)
    }
}

@MainActor
private final class PromptTemplatePanel: NSPanel {
    private(set) var returnIsDown = false

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown where event.keyCode == 36 || event.keyCode == 76:
            returnIsDown = true
        case .keyUp where event.keyCode == 36 || event.keyCode == 76:
            returnIsDown = false
        default:
            break
        }
        super.sendEvent(event)
    }
}

@MainActor
final class PromptTemplateWindowController: NSWindowController, NSWindowDelegate {
    private var coordinator: TemplateUseCoordinator?

    func show(_ coordinator: TemplateUseCoordinator, adjacentTo anchor: NSWindow? = nil) {
        self.coordinator?.cancel()
        self.coordinator = coordinator
        let hosting = NSHostingController(
            rootView: PromptTemplateForm(coordinator: coordinator, showsHeader: false)
        )
        let size = Self.contentSize(for: coordinator)
        let window = PromptTemplatePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        window.contentViewController = hosting
        window.setContentSize(size)
        window.title = Self.windowTitle(for: coordinator)
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = false
        window.isMovableByWindowBackground = true
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = false
        window.hidesOnDeactivate = false
        window.contentMinSize = size
        window.contentMaxSize = NSSize(width: size.width, height: 760)
        window.delegate = self
        if coordinator.formPresentation == .queueCompact, let anchor, anchor.isVisible {
            Self.place(window, adjacentTo: anchor)
        } else {
            window.center()
        }
        coordinator.prepareForDelivery = { [weak window] in window?.orderOut(nil) }
        coordinator.presentationReturnIsDown = { [weak window] in window?.returnIsDown ?? true }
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
            _ = coordinator.isPreviewExpanded
            _ = coordinator.validationMessage
        } onChange: { [weak self, weak coordinator] in
            Task { @MainActor in
                guard let self, let coordinator, self.coordinator === coordinator else { return }
                switch coordinator.phase {
                case .finished, .idle:
                    self.coordinator = nil
                    self.window?.close()
                default:
                    self.resize(for: coordinator)
                    self.follow(coordinator)
                }
            }
        }
    }

    private func resize(for coordinator: TemplateUseCoordinator) {
        guard let window else { return }
        let size = Self.contentSize(for: coordinator)
        guard window.contentLayoutRect.size != size else { return }
        let desiredFrame = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: size)
        )
        let fittedFrame = TemplateWindowPlacement.resizedFrame(
            from: window.frame,
            to: desiredFrame.size,
            among: NSScreen.screens.map(\.visibleFrame)
        )
        window.contentMinSize = size
        window.contentMaxSize = NSSize(width: size.width, height: 760)
        window.setFrame(fittedFrame, display: true)
    }

    private static func contentSize(for coordinator: TemplateUseCoordinator) -> NSSize {
        switch coordinator.phase {
        case .confirming:
            return NSSize(width: 620, height: 560)
        case .failed:
            return NSSize(width: 500, height: 220)
        default:
            let size = TemplateFormPolicy.formSize(
                fieldCount: coordinator.fields.count,
                showsPreview: coordinator.isPreviewExpanded,
                hasValidation: coordinator.validationMessage != nil,
                presentation: coordinator.formPresentation,
                showsHeader: false
            )
            return NSSize(width: size.width, height: size.height)
        }
    }

    private static func windowTitle(for coordinator: TemplateUseCoordinator) -> String {
        guard !coordinator.templateTitle.isEmpty else {
            return WorkflowText.value("Fill Prompt Template", "填写 Prompt 模板")
        }
        return WorkflowText.value(
            "Fill “\(coordinator.templateTitle)”",
            "填写「\(coordinator.templateTitle)」"
        )
    }

    private static func place(_ window: NSWindow, adjacentTo anchor: NSWindow) {
        let gap: CGFloat = 12
        let visible = anchor.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? anchor.frame
        let size = window.frame.size
        let preferredRight = anchor.frame.maxX + gap
        let x = preferredRight + size.width <= visible.maxX
            ? preferredRight
            : max(visible.minX, anchor.frame.minX - gap - size.width)
        let y = min(max(visible.minY, anchor.frame.maxY - size.height), visible.maxY - size.height)
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
