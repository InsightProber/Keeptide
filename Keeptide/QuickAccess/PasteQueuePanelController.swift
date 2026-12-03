import AppKit
import Observation

@MainActor
final class PasteQueuePanelController: NSWindowController, NSWindowDelegate {
    private let coordinator: PasteQueueCoordinator
    private let onAdd: @MainActor () -> Void
    private let contentStack = NSStackView()
    private let entriesStack = NSStackView()
    private let entriesScroll = NSScrollView()
    private let collectButton = NSButton(checkboxWithTitle: "Collect new copies", target: nil, action: nil)
    private let orderButton = NSPopUpButton()
    private let statusLabel = NSTextField(labelWithString: "")
    private let reviewScroll = NSScrollView()
    private let reviewText = NSTextView()
    private let manualPasteButton = NSButton()
    private let resumeButton = NSButton()
    private let confirmButton = NSButton()
    private let cancelButton = NSButton()
    private var reviewUseID: UUID?
    private var presentationGeneration: UInt64 = 0
    private var isPresented = false
    private var hiddenForDeliveryGeneration: UInt64?

    init(coordinator: PasteQueueCoordinator, onAdd: @escaping @MainActor () -> Void = {}) {
        self.coordinator = coordinator
        self.onAdd = onAdd
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 390, height: 440),
                            styleMask: [.titled, .nonactivatingPanel, .closable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "Paste Queue"
        panel.identifier = NSUserInterfaceItemIdentifier("KeeptidePasteQueuePanel")
        panel.setAccessibilityIdentifier("KeeptidePasteQueuePanel")
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        configureContent()
        coordinator.onCommandReview = { [weak self] useID, review in
            guard let self else { return }
            self.reviewUseID = useID
            self.updateStatus("Review the complete command before pasting to Terminal.")
            self.reviewText.string = review.command.visibleText
            self.reviewScroll.isHidden = false
            self.confirmButton.isHidden = false
            self.cancelButton.isHidden = false
            self.show()
        }
        coordinator.onOutcome = { [weak self] _, outcome in self?.show(outcome) }
        followQueue()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        guard let window else { return }
        isPresented = true
        presentationGeneration &+= 1
        hiddenForDeliveryGeneration = nil
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: visible.maxX - window.frame.width - 24,
                                          y: visible.midY - window.frame.height / 2))
        }
        window.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        isPresented = false
        presentationGeneration &+= 1
        hiddenForDeliveryGeneration = nil
    }

    private func configureContent() {
        guard let window else { return }
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 8
        collectButton.target = self
        collectButton.action = #selector(toggleCollection)
        orderButton.addItems(withTitles: ["First added first", "Last added first"])
        orderButton.target = self
        orderButton.action = #selector(changeOrder)
        controls.addArrangedSubview(collectButton)
        controls.addArrangedSubview(orderButton)
        contentStack.addArrangedSubview(controls)

        entriesStack.orientation = .vertical
        entriesStack.alignment = .width
        entriesStack.spacing = 6
        entriesStack.translatesAutoresizingMaskIntoConstraints = false
        entriesStack.setContentHuggingPriority(.required, for: .vertical)
        entriesStack.setContentCompressionResistancePriority(.required, for: .vertical)
        entriesScroll.hasVerticalScroller = true
        entriesScroll.autohidesScrollers = true
        entriesScroll.drawsBackground = false
        entriesScroll.documentView = entriesStack
        entriesScroll.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(entriesScroll)
        let clipView = entriesScroll.contentView
        NSLayoutConstraint.activate([
            entriesScroll.heightAnchor.constraint(equalToConstant: 260),
            entriesScroll.widthAnchor.constraint(equalToConstant: 362),
            entriesStack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            entriesStack.topAnchor.constraint(equalTo: clipView.topAnchor),
            entriesStack.widthAnchor.constraint(equalTo: clipView.widthAnchor),
            entriesStack.heightAnchor.constraint(greaterThanOrEqualTo: clipView.heightAnchor),
        ])

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 2
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.cell?.wraps = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.widthAnchor.constraint(equalToConstant: 362).isActive = true
        statusLabel.setAccessibilityIdentifier("PasteQueueStatus")
        contentStack.addArrangedSubview(statusLabel)

        reviewText.isEditable = false
        reviewText.isSelectable = true
        reviewText.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        reviewText.textColor = .labelColor
        reviewText.backgroundColor = .textBackgroundColor
        reviewScroll.documentView = reviewText
        reviewScroll.hasVerticalScroller = true
        reviewScroll.borderType = .bezelBorder
        reviewScroll.isHidden = true
        reviewScroll.translatesAutoresizingMaskIntoConstraints = false
        reviewScroll.widthAnchor.constraint(equalToConstant: 362).isActive = true
        reviewScroll.heightAnchor.constraint(equalToConstant: 90).isActive = true
        reviewScroll.setAccessibilityIdentifier("PasteQueueCommandReview")
        contentStack.addArrangedSubview(reviewScroll)

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 8
        let addButton = button("Add…", action: #selector(addItem))
        addButton.setAccessibilityIdentifier("PasteQueueAddItem")
        addButton.toolTip = "Open Quick Access, choose a clip, then choose Add to Paste Queue."
        footer.addArrangedSubview(addButton)
        footer.addArrangedSubview(button("Undo Remove", action: #selector(undoRemoval)))
        footer.addArrangedSubview(button("Clear", action: #selector(clearQueue)))
        footer.addArrangedSubview(button("End", action: #selector(endQueue)))
        contentStack.addArrangedSubview(footer)

        let recovery = NSStackView()
        recovery.orientation = .horizontal
        recovery.spacing = 8
        configure(manualPasteButton, title: "I Pasted It", action: #selector(confirmManualPaste))
        configure(resumeButton, title: "Resume Queue", action: #selector(resumeQueue))
        configure(confirmButton, title: "Paste", action: #selector(confirmCommand))
        configure(cancelButton, title: "Cancel", action: #selector(cancelCommand))
        [manualPasteButton, resumeButton, confirmButton, cancelButton].forEach {
            $0.isHidden = true
            recovery.addArrangedSubview($0)
        }
        contentStack.addArrangedSubview(recovery)

        window.contentView = contentStack
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
        ])
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    private func configure(_ button: NSButton, title: String, action: Selector) {
        button.title = title
        button.target = self
        button.action = action
        button.bezelStyle = .rounded
    }

    private func followQueue() {
        withObservationTracking {
            rebuild()
        } onChange: { [weak self] in
            Task { @MainActor in self?.followQueue() }
        }
    }

    private func rebuild() {
        let queue = coordinator.queue
        collectButton.state = queue.isCollecting ? .on : .off
        orderButton.selectItem(at: queue.order == .firstInFirstOut ? 0 : 1)
        entriesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, entry) in queue.visibleEntries.enumerated() {
            let row = QueueRowButton(title: "\(index + 1)  \(entry.displayTitle)")
            row.toolTip = "Paste \(entry.displayTitle)"
            let queueState = index == 0 ? "next" : "queued"
            row.setAccessibilityLabel(
                "\(entry.displayTitle), \(String(describing: entry.expectedKind)), item \(index + 1) of "
                    + "\(queue.entries.count), \(queueState)"
            )
            row.recordTarget = { [weak coordinator] in coordinator?.recordCurrentTarget() }
            row.activate = { [weak self] target in
                guard let self else { return }
                let presentation = self.presentationGeneration
                Task { [weak self] in
                    guard let self else { return }
                    await self.coordinator.take(
                        entryID: entry.id, action: .paste, target: target,
                        dismiss: { [weak self] in self?.hideForDelivery(presentation: presentation) }
                    )
                }
            }
            row.reorder = { [weak self] point in self?.reorder(entryID: entry.id, releasePoint: point) }
            let controls = NSStackView()
            controls.orientation = .horizontal
            controls.alignment = .centerY
            controls.spacing = 4
            controls.addArrangedSubview(row)
            row.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.lineBreakMode = .byTruncatingTail
            row.cell?.wraps = false
            row.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            let copy = rowButton("Copy", label: "Copy \(entry.displayTitle)") { [weak self] in
                guard let self else { return }
                Task { await self.coordinator.take(entryID: entry.id, action: .copy, target: nil) }
            }
            let up = rowButton("↑", label: "Move \(entry.displayTitle) up") { [weak self] in
                self?.move(entryID: entry.id, offset: -1)
            }
            let down = rowButton("↓", label: "Move \(entry.displayTitle) down") { [weak self] in
                self?.move(entryID: entry.id, offset: 1)
            }
            let remove = rowButton("−", label: "Remove \(entry.displayTitle)") { [weak self] in
                _ = self?.coordinator.queue.remove(entryID: entry.id)
            }
            configureRowAction(copy, minimumWidth: 50)
            [up, down, remove].forEach { configureRowAction($0, minimumWidth: 28) }
            [copy, up, down, remove].forEach(controls.addArrangedSubview)
            entriesStack.addArrangedSubview(controls)
        }
        manualPasteButton.isHidden = true
        resumeButton.isHidden = true
        if reviewUseID == nil {
            reviewScroll.isHidden = true
            reviewText.string = ""
            confirmButton.isHidden = true
            cancelButton.isHidden = true
            switch queue.phase {
            case .paused(.copiedInstead(let fallback), let entryID):
                updateStatus("Copied instead (\(fallback)). Paste manually, then confirm or resume.")
                manualPasteButton.identifier = NSUserInterfaceItemIdentifier(entryID.uuidString)
                manualPasteButton.isHidden = false
                resumeButton.isHidden = false
            case .paused(.refused(let refusal), _):
                updateStatus("Queue paused: \(refusal). Remove this item and add it again if needed.")
                resumeButton.isHidden = false
            case .inactive where !queue.entries.isEmpty:
                updateStatus("Queue is not intercepting paste. Resume when ready.")
                resumeButton.isHidden = false
            default:
                updateStatus(queue.entries.isEmpty
                    ? "Add clips or turn on collection to build a queue."
                    : "Next: \(queue.nextEntry?.displayTitle ?? "Item") · Click any row to paste it.")
            }
        }
    }

    private func rowButton(_ title: String, label: String, action: @escaping @MainActor () -> Void) -> NSButton {
        let button = ClosureButton(title: title, action: action)
        button.setAccessibilityLabel(label)
        return button
    }

    private func configureRowAction(_ button: NSButton, minimumWidth: CGFloat) {
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumWidth),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])
    }

    private func updateStatus(_ value: String) {
        statusLabel.stringValue = value
        statusLabel.setAccessibilityValue(value)
    }

    private func move(entryID: UUID, offset: Int) {
        let visible = coordinator.queue.visibleEntries
        guard let source = visible.firstIndex(where: { $0.id == entryID }) else { return }
        coordinator.queue.moveVisibleEntry(from: source, to: max(0, min(visible.count - 1, source + offset)))
    }

    private func reorder(entryID: UUID, releasePoint: NSPoint) {
        let point = entriesStack.convert(releasePoint, from: nil)
        guard entriesStack.bounds.contains(point) else { return }
        let visible = coordinator.queue.visibleEntries
        guard let source = visible.firstIndex(where: { $0.id == entryID }),
              let destination = entriesStack.arrangedSubviews.indices.min(by: {
                  abs(entriesStack.arrangedSubviews[$0].frame.midY - point.y)
                      < abs(entriesStack.arrangedSubviews[$1].frame.midY - point.y)
              }) else { return }
        coordinator.queue.moveVisibleEntry(from: source, to: destination)
    }

    private func show(_ outcome: PasteOutcome) {
        reviewUseID = nil
        switch outcome {
        case .copied: updateStatus("Copied and removed from the queue.")
        case .dispatched(let target): updateStatus("Sent to \(target.name).")
        case .copiedInstead: break
        case .needsConfirmation: return
        case .refused(let refusal): updateStatus("Not used: \(refusal).")
        }
        rebuild()
        restoreAfterDeliveryIfNeeded()
    }

    private func hideForDelivery(presentation: UInt64) {
        guard isPresented, presentationGeneration == presentation, window?.isVisible == true else { return }
        hiddenForDeliveryGeneration = presentation
        window?.orderOut(nil)
    }

    /// Restore only a panel this exact row action hid. Background shortcut outcomes, a panel the person already
    /// closed, and the final successful item never make a window appear unexpectedly.
    private func restoreAfterDeliveryIfNeeded() {
        guard isPresented, hiddenForDeliveryGeneration == presentationGeneration else { return }
        hiddenForDeliveryGeneration = nil
        guard !coordinator.queue.entries.isEmpty else {
            isPresented = false
            presentationGeneration &+= 1
            return
        }
        window?.orderFront(nil)
    }

    @objc private func toggleCollection() {
        if coordinator.queue.isCollecting { coordinator.queue.pauseCollecting() }
        else { _ = coordinator.queue.startCollecting() }
    }

    @objc private func changeOrder() {
        coordinator.queue.order = orderButton.indexOfSelectedItem == 0 ? .firstInFirstOut : .lastInFirstOut
    }

    @objc private func undoRemoval() { coordinator.queue.undoLastRemoval() }
    @objc private func addItem() {
        updateStatus("In Quick Access, choose a clip, then choose Add to Paste Queue from its actions.")
        onAdd()
    }
    @objc private func clearQueue() { coordinator.queue.clear() }
    @objc private func endQueue() { coordinator.queue.stopAndClear(); close() }
    @objc private func resumeQueue() { coordinator.queue.resume() }
    @objc private func confirmManualPaste() {
        guard let raw = manualPasteButton.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        coordinator.queue.confirmManuallyPasted(entryID: id)
    }
    @objc private func confirmCommand() {
        guard let reviewUseID else { return }
        Task { await coordinator.confirmCommand(useID: reviewUseID) }
    }
    @objc private func cancelCommand() {
        guard let reviewUseID else { return }
        coordinator.cancelCommand(useID: reviewUseID)
        self.reviewUseID = nil
        rebuild()
    }
}

@MainActor
private final class ClosureButton: NSButton {
    private let closure: @MainActor () -> Void

    init(title: String, action: @escaping @MainActor () -> Void) {
        closure = action
        super.init(frame: .zero)
        self.title = title
        target = self
        self.action = #selector(runClosure)
        bezelStyle = .rounded
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func runClosure() { closure() }
}

@MainActor
private final class QueueRowButton: NSButton {
    var recordTarget: (() -> PasteTarget?)?
    var activate: ((PasteTarget?) -> Void)?
    var reorder: ((NSPoint) -> Void)?

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .regularSquare
        alignment = .left
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(activateFromAccessibility)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1 else { return }
        let target = recordTarget?()
        let origin = event.locationInWindow
        let windowNumber = event.windowNumber
        var dragged = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseDragged {
                let point = next.locationInWindow
                dragged = dragged || hypot(point.x - origin.x, point.y - origin.y) > 3
                continue
            }
            guard next.windowNumber == windowNumber else { return }
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if dragged { reorder?(next.locationInWindow) }
            else if inside { activate?(target) }
            return
        }
    }

    @objc private func activateFromAccessibility() { activate?(recordTarget?()) }
}
