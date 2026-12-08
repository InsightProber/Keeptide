import AppKit
import SwiftUI

struct SystemTestHostView: View {
    var body: some View {
        SyntheticHostAppKitView()
            .frame(minWidth: 680, minHeight: 650)
    }
}

private struct SyntheticHostAppKitView: NSViewRepresentable {
    func makeNSView(context: Context) -> SyntheticHostView {
        SyntheticHostView()
    }

    func updateNSView(_ nsView: SyntheticHostView, context: Context) {}
}

@MainActor
private final class SyntheticHostView: NSView {
    private let harness = SyntheticPasteboardHarness()
    private let statusLabel = NSTextField(labelWithString: "No synthetic payload written")
    private let detailsLabel = NSTextField(wrappingLabelWithString: "")
    private let receivedTextLabel = NSTextField(labelWithString: "")
    private let receivedPasteCountLabel = NSTextField(labelWithString: "0")
    private let receivedPasteTextLabel = NSTextField(labelWithString: "")
    private let receivedPasteModifiersLabel = NSTextField(labelWithString: "")
    private let receivedPasteSequenceLabel = NSTextField(wrappingLabelWithString: "")
    private let hostWindowNumberLabel = NSTextField(labelWithString: "")
    private let physicalStatusLabel = NSTextField(wrappingLabelWithString: "")
    private weak var directPasteReceiver: DirectPasteReceiverView?
    private var physicalStatusTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        let title = NSTextField(labelWithString: harness.isPhysicalQueueQA
            ? "Keeptide · 队列物理 ⌘V 验收" : "Synthetic System Test Host")
        title.font = .preferredFont(forTextStyle: .title2)
        let explanation = NSTextField(
            wrappingLabelWithString: harness.isPhysicalQueueQA
                ? "保持此窗口在前台并将光标留在下方接收框。依次：短按 ⌘V、按住后松开 ⌘V、再短按 ⌘V；预期 A、C、C。最后一次证明队列退出后已恢复系统粘贴。"
                : "Every pasteboard action below uses Keeptide's isolated named test pasteboard."
        )
        explanation.textColor = .secondaryLabelColor
        physicalStatusLabel.setAccessibilityIdentifier("PhysicalQueueQAStatus")
        physicalStatusLabel.textColor = .secondaryLabelColor

        let input = NSTextField(string: "")
        input.placeholderString = "Synthetic keyboard input target"
        input.setAccessibilityIdentifier("Synthetic input")

        let buttonRow = NSStackView(views: [
            makeButton("Write Text", action: #selector(writeText)),
            makeButton("Write Rich Text", action: #selector(writeRichText)),
            makeButton("Write Image", action: #selector(writeImage)),
            makeButton("Write File Reference", action: #selector(writeFileReference)),
        ])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        let inspectButton = makeButton("Inspect Synthetic Pasteboard", action: #selector(inspectPasteboard))
        let alternateButton = makeButton("Write Alternate Text", action: #selector(writeAlternateText))
        let keyButton = makeButton("Write Text With Key", action: #selector(writeTextWithKey))
        let dropReceiver = DropView { [weak self] urls in
            self?.harness.receiveDroppedFiles(urls)
            self?.refreshStatus()
        }
        let dropLabel = NSTextField(labelWithString: "Drop synthetic test files here")
        dropLabel.textColor = .secondaryLabelColor
        dropLabel.alignment = .center

        let dropContainer = NSView()
        dropContainer.addSubview(dropReceiver)
        dropContainer.addSubview(dropLabel)
        dropReceiver.translatesAutoresizingMaskIntoConstraints = false
        dropLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dropReceiver.leadingAnchor.constraint(equalTo: dropContainer.leadingAnchor),
            dropReceiver.trailingAnchor.constraint(equalTo: dropContainer.trailingAnchor),
            dropReceiver.topAnchor.constraint(equalTo: dropContainer.topAnchor),
            dropReceiver.bottomAnchor.constraint(equalTo: dropContainer.bottomAnchor),
            dropLabel.centerXAnchor.constraint(equalTo: dropContainer.centerXAnchor),
            dropLabel.centerYAnchor.constraint(equalTo: dropContainer.centerYAnchor),
            dropContainer.heightAnchor.constraint(equalToConstant: 120),
        ])

        statusLabel.font = .preferredFont(forTextStyle: .headline)
        statusLabel.setAccessibilityIdentifier("Synthetic host status")
        detailsLabel.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        detailsLabel.isSelectable = true
        receivedTextLabel.setAccessibilityIdentifier("ReceivedSyntheticText")
        let pasteReceiver = makePasteReceiver()

        let arrangedViews: [NSView]
        if harness.isPhysicalQueueQA {
            arrangedViews = [title, explanation, physicalStatusLabel, pasteReceiver]
        } else {
            arrangedViews = [
                title, explanation, input, buttonRow, alternateButton, keyButton, inspectButton, dropContainer,
                statusLabel, detailsLabel, receivedTextLabel, pasteReceiver,
            ]
        }
        let stack = NSStackView(views: arrangedViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -24),
            dropContainer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pasteReceiver.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        if harness.isPhysicalQueueQA {
            harness.preparePhysicalQueueQA()
            refreshPhysicalStatus()
            physicalStatusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPhysicalStatus() }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hostWindowNumberLabel.stringValue = window.map { String($0.windowNumber) } ?? ""
        if harness.isPhysicalQueueQA, let directPasteReceiver {
            DispatchQueue.main.async { [weak self, weak directPasteReceiver] in
                guard let self, let directPasteReceiver else { return }
                self.window?.makeFirstResponder(directPasteReceiver)
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            physicalStatusTimer?.invalidate()
            physicalStatusTimer = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Below the pasteboard controls: a text area that takes ⌘V from this session's named pasteboard, a password
    /// field for the secure input check, and what the text area last received.
    private func makePasteReceiver() -> NSView {
        let title = NSTextField(labelWithString: harness.isPhysicalQueueQA ? "实际接收记录" : "Paste Receiver")
        title.font = .preferredFont(forTextStyle: .headline)

        let scrollView = DirectPasteReceiverView.scrollableTextView()
        scrollView.borderType = .bezelBorder
        guard let receiver = scrollView.documentView as? DirectPasteReceiverView else {
            fatalError("The scrollable text view is not a paste receiver")
        }
        receiver.isRichText = false
        receiver.font = .systemFont(ofSize: NSFont.systemFontSize)
        receiver.setAccessibilityIdentifier("DirectPasteReceiver")
        directPasteReceiver = receiver
        receiver.onPaste = { [weak self, weak receiver] modifiers in
            guard let self else { return "" }
            let text = harness.receivePaste(modifiers: modifiers, windowNumber: receiver?.window?.windowNumber)
            refreshStatus()
            return text
        }

        let secureField = NSSecureTextField(string: "")
        secureField.placeholderString = "Synthetic secure input"
        secureField.setAccessibilityIdentifier("SyntheticSecureField")

        receivedPasteCountLabel.setAccessibilityIdentifier("ReceivedPasteCount")
        receivedPasteTextLabel.setAccessibilityIdentifier("ReceivedPasteText")
        receivedPasteModifiersLabel.setAccessibilityIdentifier("ReceivedPasteModifiers")
        receivedPasteSequenceLabel.setAccessibilityIdentifier("ReceivedPasteSequence")
        hostWindowNumberLabel.setAccessibilityIdentifier("HostWindowNumber")
        let grid = NSGridView(views: [
            [caption(harness.isPhysicalQueueQA ? "已接收" : "Pastes received"), receivedPasteCountLabel,
             caption(harness.isPhysicalQueueQA ? "修饰键" : "Modifiers"), receivedPasteModifiersLabel],
            [caption(harness.isPhysicalQueueQA ? "最后文本" : "Last paste"), receivedPasteTextLabel,
             caption(harness.isPhysicalQueueQA ? "窗口号" : "Window number"), hostWindowNumberLabel],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        grid.column(at: 1).width = 220

        let section = NSStackView(views: [title, scrollView, secureField, grid, receivedPasteSequenceLabel])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 6
        NSLayoutConstraint.activate([
            scrollView.widthAnchor.constraint(equalTo: section.widthAnchor),
            scrollView.heightAnchor.constraint(equalToConstant: 56),
            secureField.widthAnchor.constraint(equalToConstant: 260),
        ])
        return section
    }

    private func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func makeButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    @objc private func writeText() { harness.writeText(); refreshStatus() }
    @objc private func writeAlternateText() { harness.writeAlternateText(); refreshStatus() }
    @objc private func writeTextWithKey() { harness.writeTextWithKey(); refreshStatus() }
    @objc private func writeRichText() { harness.writeRichText(); refreshStatus() }
    @objc private func writeImage() { harness.writeImage(); refreshStatus() }
    @objc private func writeFileReference() { harness.writeFileReference(); refreshStatus() }
    @objc private func inspectPasteboard() { harness.inspectSyntheticPasteboard(); refreshStatus() }

    private func refreshStatus() {
        statusLabel.stringValue = harness.status
        detailsLabel.stringValue = harness.receivedTypes.joined(separator: "\n")
        receivedTextLabel.stringValue = harness.receivedText
        receivedPasteCountLabel.stringValue = String(harness.receivedPasteCount)
        receivedPasteTextLabel.stringValue = harness.receivedPasteText
        receivedPasteModifiersLabel.stringValue = harness.receivedPasteModifiers
        receivedPasteSequenceLabel.stringValue = harness.receivedPastes.enumerated().map { index, paste in
            "\(index + 1)\t\(paste.modifiers)\t\(paste.text)"
        }.joined(separator: "\n")
    }

    private func refreshPhysicalStatus() {
        physicalStatusLabel.stringValue = harness.physicalQueueStatus()
    }
}
