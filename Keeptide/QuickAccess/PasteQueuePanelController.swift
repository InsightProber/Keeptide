import AppKit
import Observation

@MainActor
final class PasteQueuePanelController: NSWindowController, NSWindowDelegate {
  private enum RecoveryAction { case confirmManualPaste, removeRefusedEntry }

  private let coordinator: PasteQueueCoordinator
  private let onAdd: @MainActor () -> Void
  private let completionFeedback = QueueCompletionFeedbackController(duration: .seconds(2))
  private let root = NSStackView()
  private let header = QueueHeaderStackView()
  private let countLabel = CapsuleLabel()
  private let pauseButton = NSButton()
  private let moreButton = NSButton()
  private let nextCard = QueueNextCard()
  private let entriesStack = NSStackView()
  private let entriesScroll = NSScrollView()
  private var entriesHeightConstraint: NSLayoutConstraint!
  private let emptyState = QueueEmptyStateView()
  private let recoveryAlert = QueueRecoveryAlertView()
  private let statusLabel = NSTextField(labelWithString: "")
  private let collectionDot = NSImageView()
  private let collectionLabel = NSTextField(labelWithString: "")
  private let orderButton = NSButton()
  private let endButton = NSButton()
  private let addButton = NSButton()
  private let manualPasteButton = NSButton()
  private let resumeButton = NSButton()
  private let reviewContainer = QueueCommandReviewView()
  private var reviewUseID: UUID?
  private var recoveryAction: RecoveryAction?
  private var presentationGeneration: UInt64 = 0
  private var isPresented = false
  private var hiddenForDeliveryGeneration: UInt64?
  private var hasPositionedWindow = false

  init(coordinator: PasteQueueCoordinator, onAdd: @escaping @MainActor () -> Void = {}) {
    self.coordinator = coordinator
    self.onAdd = onAdd
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 326, height: 381),
      styleMask: [.titled, .nonactivatingPanel, .closable, .fullSizeContentView],
      backing: .buffered, defer: false
    )
    super.init(window: panel)
    panel.title = WorkflowText.value("Paste Queue", "粘贴队列")
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isMovableByWindowBackground = false
    panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
    panel.standardWindowButton(.zoomButton)?.isHidden = true
    panel.identifier = NSUserInterfaceItemIdentifier("KeeptidePasteQueuePanel")
    panel.setAccessibilityIdentifier("KeeptidePasteQueuePanel")
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    panel.minSize = NSSize(width: 316, height: 230)
    panel.delegate = self
    configureContent()
    coordinator.onCommandReview = { [weak self] useID, review in
      guard let self else { return }
      self.reviewUseID = useID
      self.reviewContainer.command = review.command.visibleText
      self.rebuild()
      self.show()
    }
    coordinator.onOutcome = { [weak self] _, outcome in self?.show(outcome) }
    followQueue()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  var completionFeedbackWindow: NSWindow? { completionFeedback.window }

  func show() {
    guard let window else { return }
    isPresented = true
    presentationGeneration &+= 1
    hiddenForDeliveryGeneration = nil
    if !hasPositionedWindow, let screen = NSScreen.main ?? NSScreen.screens.first {
      let visible = screen.visibleFrame
      window.setFrameOrigin(
        NSPoint(
          x: visible.maxX - window.frame.width - 24,
          y: visible.midY - window.frame.height / 2))
      hasPositionedWindow = true
    }
    window.orderFrontRegardless()
  }

  func windowWillClose(_ notification: Notification) {
    // A real close pauses capture but retains queued work. Delivery only orders the panel out.
    coordinator.queue.pauseCollecting()
    isPresented = false
    presentationGeneration &+= 1
    hiddenForDeliveryGeneration = nil
  }

  private func configureContent() {
    guard let window else { return }
    root.orientation = .vertical
    root.alignment = .width
    root.spacing = 10
    root.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 12, right: 14)
    root.translatesAutoresizingMaskIntoConstraints = false
    configureHeader()
    root.addArrangedSubview(header)
    nextCard.setAccessibilityIdentifier("PasteQueueNext")
    root.addArrangedSubview(nextCard)
    nextCard.heightAnchor.constraint(equalToConstant: 42).isActive = true
    recoveryAlert.setAccessibilityIdentifier("PasteQueueRecoveryAlert")
    recoveryAlert.isHidden = true
    root.addArrangedSubview(recoveryAlert)
    configureEntries()
    root.addArrangedSubview(entriesScroll)
    emptyState.setAccessibilityIdentifier("PasteQueueEmptyState")
    emptyState.isHidden = true
    root.addArrangedSubview(emptyState)
    emptyState.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
    reviewContainer.isHidden = true
    reviewContainer.onConfirm = { [weak self] in self?.confirmCommand() }
    reviewContainer.onCancel = { [weak self] in self?.cancelCommand() }
    root.addArrangedSubview(reviewContainer)
    configureRecoveryButtons()
    configureFooter()
    for view in root.arrangedSubviews {
      view.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28).isActive = true
    }

    window.contentView = QueuePanelBackgroundView()
    guard let content = window.contentView else { return }
    content.addSubview(root)
    NSLayoutConstraint.activate([
      root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      root.topAnchor.constraint(equalTo: content.topAnchor),
      root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
  }

  private func configureHeader() {
    header.orientation = .horizontal
    header.alignment = .centerY
    header.distribution = .fill
    header.spacing = 8
    // Keep the compact full-size title bar draggable without letting its close button cover the queue title.
    header.edgeInsets = NSEdgeInsets(top: 0, left: 24, bottom: 0, right: 0)
    header.setAccessibilityIdentifier("PasteQueueHeader")
    let icon = NSImageView(
      image: NSImage(systemSymbolName: "square.stack.3d.up.fill", accessibilityDescription: nil)
        ?? NSImage())
    icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
    icon.contentTintColor = .systemBlue
    header.addArrangedSubview(icon)
    let title = QueueDragTitleField(
      labelWithString: WorkflowText.value("Paste Queue", "粘贴队列"))
    title.font = .systemFont(ofSize: 15, weight: .semibold)
    title.setAccessibilityIdentifier("PasteQueueWindowTitle")
    title.setContentCompressionResistancePriority(.required, for: .horizontal)
    header.addArrangedSubview(title)
    countLabel.setAccessibilityIdentifier("PasteQueueCount")
    header.addArrangedSubview(countLabel)
    let dragHandle = QueueDragHandleView()
    dragHandle.setContentHuggingPriority(.init(1), for: .horizontal)
    dragHandle.setAccessibilityIdentifier("PasteQueueDragHandle")
    dragHandle.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    dragHandle.heightAnchor.constraint(equalToConstant: 30).isActive = true
    header.addArrangedSubview(dragHandle)
    configureSymbolButton(
      pauseButton, symbol: "pause.fill",
      accessibility: WorkflowText.value("Pause collection", "暂停收集"),
      action: #selector(toggleCollection))
    pauseButton.setAccessibilityIdentifier("PasteQueuePause")
    header.addArrangedSubview(pauseButton)
    configureSymbolButton(
      moreButton, symbol: "ellipsis", accessibility: WorkflowText.value("Queue actions", "队列操作"),
      action: #selector(showMoreMenu))
    moreButton.setAccessibilityIdentifier("PasteQueueMore")
    header.addArrangedSubview(moreButton)
    header.heightAnchor.constraint(equalToConstant: 30).isActive = true
  }

  private func configureEntries() {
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
    entriesScroll.setAccessibilityIdentifier("PasteQueueEntries")
    let clip = entriesScroll.contentView
    entriesHeightConstraint = entriesScroll.heightAnchor.constraint(equalToConstant: 210)
    NSLayoutConstraint.activate([
      entriesHeightConstraint,
      entriesStack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      entriesStack.topAnchor.constraint(equalTo: clip.topAnchor),
      entriesStack.widthAnchor.constraint(equalTo: clip.widthAnchor),
      entriesStack.heightAnchor.constraint(greaterThanOrEqualTo: clip.heightAnchor),
    ])
  }

  private func configureRecoveryButtons() {
    let buttons = NSStackView()
    buttons.orientation = .vertical
    buttons.alignment = .width
    buttons.spacing = 7
    configure(
      manualPasteButton, title: WorkflowText.value("I pasted it — remove item", "已手动粘贴，移除此项"),
      action: #selector(performRecoveryAction))
    manualPasteButton.setAccessibilityIdentifier("PasteQueueManualDone")
    configure(
      resumeButton, title: WorkflowText.value("Resume queue", "重新启用队列"),
      action: #selector(resumeQueue))
    resumeButton.keyEquivalent = "\r"
    resumeButton.bezelColor = .systemBlue
    resumeButton.setAccessibilityIdentifier("PasteQueueResume")
    [manualPasteButton, resumeButton].forEach {
      $0.isHidden = true
      $0.heightAnchor.constraint(equalToConstant: 32).isActive = true
      buttons.addArrangedSubview($0)
    }
    root.addArrangedSubview(buttons)
  }

  private func configureFooter() {
    let divider = NSBox()
    divider.boxType = .separator
    root.addArrangedSubview(divider)
    let statusRow = NSStackView()
    statusRow.orientation = .horizontal
    statusRow.alignment = .centerY
    statusRow.spacing = 7
    collectionDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
    collectionDot.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .bold)
    statusRow.addArrangedSubview(collectionDot)
    collectionLabel.font = .systemFont(ofSize: 11, weight: .medium)
    collectionLabel.textColor = .secondaryLabelColor
    collectionLabel.setAccessibilityIdentifier("PasteQueueCollectStatus")
    statusRow.addArrangedSubview(collectionLabel)
    statusRow.addArrangedSubview(NSView())
    configureTextButton(orderButton, title: "", action: #selector(showOrderMenu))
    orderButton.setAccessibilityIdentifier("PasteQueueOrder")
    statusRow.addArrangedSubview(orderButton)
    configureTextButton(
      endButton, title: WorkflowText.value("End", "结束"), action: #selector(endQueue))
    endButton.contentTintColor = .systemRed
    endButton.setAccessibilityIdentifier("PasteQueueEnd")
    statusRow.addArrangedSubview(endButton)
    root.addArrangedSubview(statusRow)

    let helperRow = NSStackView()
    helperRow.orientation = .horizontal
    helperRow.alignment = .centerY
    helperRow.spacing = 8
    statusLabel.maximumNumberOfLines = 2
    statusLabel.lineBreakMode = .byTruncatingTail
    statusLabel.textColor = .tertiaryLabelColor
    statusLabel.font = .systemFont(ofSize: 10.5)
    statusLabel.setAccessibilityIdentifier("PasteQueueStatus")
    helperRow.addArrangedSubview(statusLabel)
    helperRow.addArrangedSubview(NSView())
    configureTextButton(
      addButton, title: WorkflowText.value("Add…", "添加…"), action: #selector(addItem))
    addButton.setAccessibilityIdentifier("PasteQueueAddItem")
    addButton.toolTip = WorkflowText.value(
      "Open Quick Access, choose a clip, then choose Add to Paste Queue.", "打开快速访问，选择内容后使用“加入粘贴队列”。"
    )
    helperRow.addArrangedSubview(addButton)
    root.addArrangedSubview(helperRow)
  }

  private func configureSymbolButton(
    _ button: NSButton, symbol: String, accessibility: String, action: Selector
  ) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)
    button.imagePosition = .imageOnly
    button.bezelStyle = .accessoryBarAction
    button.isBordered = false
    button.target = self
    button.action = action
    button.setAccessibilityLabel(accessibility)
    button.widthAnchor.constraint(equalToConstant: 28).isActive = true
    button.heightAnchor.constraint(equalToConstant: 28).isActive = true
  }

  private func configureTextButton(_ button: NSButton, title: String, action: Selector) {
    button.title = title
    button.font = .systemFont(ofSize: 11, weight: .medium)
    button.isBordered = false
    button.target = self
    button.action = action
  }

  private func configure(_ button: NSButton, title: String, action: Selector) {
    button.title = title
    button.target = self
    button.action = action
    button.bezelStyle = .rounded
    button.font = .systemFont(ofSize: 12, weight: .medium)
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
    let entries = queue.visibleEntries
    let count = entries.count
    entriesHeightConstraint.constant = min(max(CGFloat(count) * 62, 62), 210)
    defer { resizeWindow(entryCount: count, phase: queue.phase) }
    countLabel.stringValue = WorkflowText.value("\(count)", "\(count) 项")
    countLabel.toolTip = WorkflowText.value("\(count) items", "\(count) 项")
    pauseButton.image = NSImage(
      systemSymbolName: queue.isCollecting ? "pause.fill" : "play.fill",
      accessibilityDescription: nil)
    pauseButton.setAccessibilityLabel(
      queue.isCollecting
        ? WorkflowText.value("Pause collection", "暂停收集")
        : WorkflowText.value("Start collection", "开始收集"))
    collectionDot.contentTintColor = queue.isCollecting ? .systemGreen : .systemOrange
    collectionLabel.stringValue =
      queue.isCollecting
      ? WorkflowText.value("Collecting new copies", "正在收集新复制")
      : WorkflowText.value("Collection paused", "新复制收集已暂停")
    orderButton.title =
      queue.order == .firstInFirstOut
      ? WorkflowText.value("First in, first out", "先加入先用")
      : WorkflowText.value("Last in, first out", "后加入先用")

    entriesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    for (index, entry) in entries.enumerated() {
      let row = QueueRowButton(entry: entry, index: index, count: count, isNext: index == 0)
      row.recordTarget = { [weak coordinator] in coordinator?.recordCurrentTarget() }
      row.activate = { [weak self] target in
        self?.take(entry: entry, action: .paste, target: target)
      }
      row.reorder = { [weak self] point in self?.reorder(entryID: entry.id, releasePoint: point) }
      row.menu = entryMenu(for: entry, visibleIndex: index, count: count)
      entriesStack.addArrangedSubview(row)
      NSLayoutConstraint.activate([
        row.widthAnchor.constraint(equalTo: entriesStack.widthAnchor),
        row.heightAnchor.constraint(equalToConstant: 56),
      ])
    }

    moreButton.menu = queueMenu()
    let isReviewing = reviewUseID != nil
    reviewContainer.isHidden = !isReviewing
    entriesScroll.isHidden = entries.isEmpty || isReviewing
    emptyState.isHidden = !entries.isEmpty || isReviewing
    nextCard.isHidden = entries.isEmpty || isReviewing
    recoveryAlert.isHidden = true
    manualPasteButton.isHidden = true
    resumeButton.isHidden = true
    recoveryAction = nil
    guard !isReviewing else {
      countLabel.stringValue = WorkflowText.value("Review", "待确认")
      updateStatus(
        visible: WorkflowText.value("Reviewing complete Terminal text", "正在确认发送到终端的完整文本"),
        accessibility: "Review the complete command before pasting to Terminal.")
      return
    }

    switch queue.phase {
    case .paused(.copiedInstead(let fallback), let entryID):
      nextCard.isHidden = true
      let title: String
      switch fallback {
      case .targetChanged:
        title = WorkflowText.value("Target window changed", "目标窗口已改变")
      case .notPermitted:
        title = WorkflowText.value("Direct Paste permission needed", "需要直接粘贴权限")
      default:
        title = WorkflowText.value("Copied, not sent", "已复制但未发送")
      }
      let name =
        entries.first(where: { $0.id == entryID })?.displayTitle
        ?? WorkflowText.value("This item", "此项")
      recoveryAlert.configure(
        title: title,
        titleIdentifier: fallback == .notPermitted ? "PasteQueuePermissionNeeded" : nil,
        message: WorkflowText.value(
          "\(name) was copied to the clipboard but was not sent. It remains in the queue.",
          "\(name) 已复制到剪贴板，但没有发送。该项仍保留在队列中。"))
      recoveryAlert.isHidden = false
      manualPasteButton.title = WorkflowText.value("I pasted it — remove item", "已手动粘贴，移除此项")
      manualPasteButton.identifier = NSUserInterfaceItemIdentifier(entryID.uuidString)
      manualPasteButton.isHidden = false
      resumeButton.isHidden = false
      recoveryAction = .confirmManualPaste
      countLabel.stringValue = WorkflowText.value("Paused", "已暂停")
      updateStatus(
        visible: WorkflowText.value("⌘V is normal system paste", "⌘V 现在为系统手动粘贴"),
        accessibility: "Copied instead (\(fallback)). Paste manually, then confirm or resume.")
    case .paused(.refused(let refusal), let entryID):
      nextCard.isHidden = true
      recoveryAlert.configure(
        title: WorkflowText.value("This source is no longer available", "来源已失效"),
        message: WorkflowText.value(
          "The item was not used. Remove it, then add the current source again if needed.",
          "此项没有发送。可移除后，从当前来源重新加入。"))
      recoveryAlert.isHidden = false
      manualPasteButton.title = WorkflowText.value("Remove this item", "移除此项")
      manualPasteButton.identifier = NSUserInterfaceItemIdentifier(entryID.uuidString)
      manualPasteButton.isHidden = false
      resumeButton.isHidden = false
      recoveryAction = .removeRefusedEntry
      countLabel.stringValue = WorkflowText.value("Paused", "已暂停")
      updateStatus(
        visible: WorkflowText.value("Queue paused safely", "队列已安全暂停"),
        accessibility: "Queue paused: \(refusal). Remove this item and add it again if needed.")
    case .inactive where !entries.isEmpty:
      nextCard.isHidden = true
      resumeButton.isHidden = false
      countLabel.stringValue = WorkflowText.value("Paused", "已暂停")
      updateStatus(
        visible: WorkflowText.value("⌘V is normal system paste", "系统普通 ⌘V 已恢复"),
        accessibility: "Queue is not intercepting paste. Resume when ready.")
    default:
      if let next = queue.nextEntry {
        nextCard.configure(title: next.displayTitle)
        updateStatus(
          visible: WorkflowText.value("Click any item to paste it directly", "点击任意项可直接粘贴"),
          accessibility: "Next: \(next.displayTitle) · Click any row to paste it.")
      } else {
        emptyState.configure(
          title: WorkflowText.value("Queue is empty", "队列为空"),
          message: WorkflowText.value(
            "Add from history or snippets, or collect new copies.", "可从历史记录、片段加入，或持续收集新的复制内容。"))
        updateStatus(
          visible: WorkflowText.value("Normal ⌘V has been restored", "系统普通 ⌘V 已恢复"),
          accessibility: "Add clips or turn on collection to build a queue.")
      }
    }
  }

  private func updateStatus(visible: String, accessibility: String) {
    statusLabel.stringValue = visible
    statusLabel.setAccessibilityValue(accessibility)
  }

  private func resizeWindow(entryCount: Int, phase: PasteQueuePhase) {
    guard let window else { return }
    let targetSize: NSSize
    if reviewUseID != nil {
      targetSize = NSSize(width: 440, height: 410)
    } else if entryCount == 0 {
      targetSize = NSSize(width: 326, height: 248)
    } else if case .paused = phase {
      targetSize = NSSize(width: 390, height: min(456, 344 + min(CGFloat(entryCount), 2) * 56))
    } else {
      targetSize = NSSize(width: 326, height: min(405, 195 + min(CGFloat(entryCount) * 62, 210)))
    }
    guard
      abs(window.frame.height - targetSize.height) > 0.5
        || abs(window.frame.width - targetSize.width) > 0.5
    else { return }
    let current = window.frame
    window.setFrame(
      NSRect(
        x: current.minX, y: current.maxY - targetSize.height, width: targetSize.width,
        height: targetSize.height),
      display: window.isVisible,
      animate: false
    )
  }

  private func take(entry: PasteQueueEntry, action: PasteQueueAction, target: PasteTarget?) {
    let presentation = presentationGeneration
    if action == .paste {
      Task { [weak self] in
        guard let self else { return }
        await coordinator.take(
          entryID: entry.id, action: action, target: target,
          dismiss: { [weak self] in self?.hideForDelivery(presentation: presentation) }
        )
      }
    } else {
      Task { [weak self] in
        guard let self else { return }
        await coordinator.take(entryID: entry.id, action: action, target: target)
      }
    }
  }

  private func entryMenu(for entry: PasteQueueEntry, visibleIndex: Int, count: Int) -> NSMenu {
    let menu = NSMenu()
    menu.addItem(
      ClosureMenuItem(title: WorkflowText.value("Paste now", "立即粘贴")) { [weak self] in
        self?.take(entry: entry, action: .paste, target: self?.coordinator.recordCurrentTarget())
      })
    menu.addItem(
      ClosureMenuItem(title: WorkflowText.value("Copy item", "复制此项")) { [weak self] in
        self?.take(entry: entry, action: .copy, target: nil)
      })
    menu.addItem(.separator())
    let up = ClosureMenuItem(title: WorkflowText.value("Move earlier", "向前移动")) { [weak self] in
      self?.move(entryID: entry.id, offset: -1)
    }
    up.isEnabled = visibleIndex > 0
    menu.addItem(up)
    let down = ClosureMenuItem(title: WorkflowText.value("Move later", "向后移动")) { [weak self] in
      self?.move(entryID: entry.id, offset: 1)
    }
    down.isEnabled = visibleIndex + 1 < count
    menu.addItem(down)
    menu.addItem(.separator())
    menu.addItem(
      ClosureMenuItem(title: WorkflowText.value("Remove item", "移除此项")) { [weak self] in
        _ = self?.coordinator.queue.remove(entryID: entry.id)
      })
    return menu
  }

  private func queueMenu() -> NSMenu {
    let queue = coordinator.queue
    let menu = NSMenu()
    if let next = queue.nextEntry {
      let copyNext = ClosureMenuItem(title: WorkflowText.value("Copy next item", "复制下一项")) {
        [weak self] in self?.take(entry: next, action: .copy, target: nil)
      }
      copyNext.identifier = NSUserInterfaceItemIdentifier("PasteQueueCopyNext")
      menu.addItem(copyNext)
      let removeNext = ClosureMenuItem(title: WorkflowText.value("Remove next item", "移除下一项")) {
        [weak self] in _ = self?.coordinator.queue.remove(entryID: next.id)
      }
      removeNext.identifier = NSUserInterfaceItemIdentifier("PasteQueueRemoveNext")
      menu.addItem(removeNext)
      menu.addItem(.separator())
    }
    let order = NSMenuItem(
      title: WorkflowText.value("Use order", "使用顺序"), action: nil, keyEquivalent: "")
    let orderMenu = NSMenu()
    let fifo = ClosureMenuItem(title: WorkflowText.value("First in, first out", "先加入先用")) {
      [weak self] in self?.coordinator.queue.order = .firstInFirstOut
    }
    fifo.state = queue.order == .firstInFirstOut ? .on : .off
    orderMenu.addItem(fifo)
    let lifo = ClosureMenuItem(title: WorkflowText.value("Last in, first out", "后加入先用")) {
      [weak self] in self?.coordinator.queue.order = .lastInFirstOut
    }
    lifo.state = queue.order == .lastInFirstOut ? .on : .off
    orderMenu.addItem(lifo)
    menu.setSubmenu(orderMenu, for: order)
    menu.addItem(order)
    menu.addItem(
      ClosureMenuItem(
        title: queue.isCollecting
          ? WorkflowText.value("Pause collection", "暂停收集新复制")
          : WorkflowText.value("Start collection", "开始收集新复制")
      ) { [weak self] in self?.toggleCollection() })
    menu.addItem(.separator())
    let undoRemoval = ClosureMenuItem(title: WorkflowText.value("Undo removal", "撤销移除")) {
      [weak self] in self?.coordinator.queue.undoLastRemoval()
    }
    undoRemoval.identifier = NSUserInterfaceItemIdentifier("PasteQueueUndoRemoval")
    menu.addItem(undoRemoval)
    menu.addItem(
      ClosureMenuItem(title: WorkflowText.value("End queue", "结束队列")) { [weak self] in
        self?.endQueue()
      })
    return menu
  }

  private func move(entryID: UUID, offset: Int) {
    let visible = coordinator.queue.visibleEntries
    guard let source = visible.firstIndex(where: { $0.id == entryID }) else { return }
    coordinator.queue.moveVisibleEntry(
      from: source, to: max(0, min(visible.count - 1, source + offset)))
  }

  private func reorder(entryID: UUID, releasePoint: NSPoint) {
    let point = entriesStack.convert(releasePoint, from: nil)
    guard entriesStack.bounds.contains(point) else { return }
    let visible = coordinator.queue.visibleEntries
    guard let source = visible.firstIndex(where: { $0.id == entryID }),
      let destination = entriesStack.arrangedSubviews.indices.min(by: {
        abs(entriesStack.arrangedSubviews[$0].frame.midY - point.y)
          < abs(entriesStack.arrangedSubviews[$1].frame.midY - point.y)
      })
    else { return }
    coordinator.queue.moveVisibleEntry(from: source, to: destination)
  }

  private func show(_ outcome: PasteOutcome) {
    if case .needsConfirmation = outcome { return }
    let completedLastPaste: Bool
    if case .dispatched = outcome {
      completedLastPaste = coordinator.queue.entries.isEmpty
    } else {
      completedLastPaste = false
    }
    reviewUseID = nil
    rebuild()
    restoreAfterDeliveryIfNeeded()
    if completedLastPaste, let frame = window?.frame {
      completionFeedback.show(
        WorkflowText.value("Queue complete · System ⌘V restored", "本次队列已完成 · 已恢复系统 ⌘V"),
        centeredOn: frame
      )
    }
  }

  private func hideForDelivery(presentation: UInt64) {
    guard isPresented, presentationGeneration == presentation, window?.isVisible == true else {
      return
    }
    hiddenForDeliveryGeneration = presentation
    window?.orderOut(nil)
  }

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
    if coordinator.queue.isCollecting {
      coordinator.queue.pauseCollecting()
    } else {
      _ = coordinator.queue.startCollecting()
    }
  }
  @objc private func showMoreMenu() {
    moreButton.menu?.popUp(
      positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.minY), in: moreButton)
  }
  @objc private func showOrderMenu() {
    let menu = NSMenu()
    menu.addItem(
      ClosureMenuItem(title: WorkflowText.value("First in, first out", "先加入先用")) { [weak self] in
        self?.coordinator.queue.order = .firstInFirstOut
      })
    menu.addItem(
      ClosureMenuItem(title: WorkflowText.value("Last in, first out", "后加入先用")) { [weak self] in
        self?.coordinator.queue.order = .lastInFirstOut
      })
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: orderButton.bounds.minY), in: orderButton)
  }
  @objc private func addItem() {
    updateStatus(
      visible: WorkflowText.value("Choose an item, then add it to the queue", "选择内容后，使用“加入粘贴队列”"),
      accessibility:
        "In Quick Access, choose a clip, then choose Add to Paste Queue from its actions.")
    onAdd()
  }
  @objc private func endQueue() {
    coordinator.queue.stopAndClear()
    close()
  }
  @objc private func resumeQueue() { coordinator.queue.resume() }
  @objc private func performRecoveryAction() {
    guard let raw = manualPasteButton.identifier?.rawValue, let id = UUID(uuidString: raw) else {
      return
    }
    switch recoveryAction {
    case .confirmManualPaste: coordinator.queue.confirmManuallyPasted(entryID: id)
    case .removeRefusedEntry: _ = coordinator.queue.remove(entryID: id)
    case nil: break
    }
  }
  private func confirmCommand() {
    guard let reviewUseID else { return }
    Task { await coordinator.confirmCommand(useID: reviewUseID) }
  }
  private func cancelCommand() {
    guard let reviewUseID else { return }
    coordinator.cancelCommand(useID: reviewUseID)
    self.reviewUseID = nil
    rebuild()
  }
}

@MainActor
private final class QueueCompletionFeedbackController {
  private let duration: Duration
  private var panel: QueueCompletionPanel?
  private var hiding: Task<Void, Never>?

  var window: NSWindow? { panel }

  init(duration: Duration) {
    self.duration = duration
  }

  func show(_ announcement: String, centeredOn frame: NSRect) {
    let panel = panel ?? QueueCompletionPanel()
    self.panel = panel
    panel.setAccessibilityLabel(announcement)
    panel.setFrame(
      NSRect(
        x: frame.midX - panel.frame.width / 2,
        y: frame.midY - panel.frame.height / 2,
        width: panel.frame.width,
        height: panel.frame.height),
      display: true)
    panel.orderFrontRegardless()
    NSAccessibility.post(
      element: panel,
      notification: .announcementRequested,
      userInfo: [
        .announcement: announcement,
        .priority: NSAccessibilityPriorityLevel.high.rawValue,
      ])
    hiding?.cancel()
    hiding = Task { [weak self, duration] in
      try? await Task.sleep(for: duration)
      guard !Task.isCancelled else { return }
      self?.panel?.orderOut(nil)
    }
  }
}

@MainActor
private final class QueueCompletionPanel: NSPanel {
  init() {
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 326, height: 246),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isFloatingPanel = true
    level = .floating
    ignoresMouseEvents = true
    hasShadow = true
    isOpaque = false
    backgroundColor = .clear
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    setAccessibilityIdentifier("PasteQueueCompletionPanel")
    contentView = makeContent()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  private func makeContent() -> NSView {
    let background = QueuePanelBackgroundView(frame: .zero)
    background.layer?.cornerRadius = 16
    background.layer?.masksToBounds = true

    let root = NSStackView()
    root.orientation = .vertical
    root.alignment = .centerX
    root.spacing = 0
    root.translatesAutoresizingMaskIntoConstraints = false
    background.addSubview(root)

    let header = NSStackView()
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 8
    header.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
    let stackIcon = symbolView("square.stack.3d.up.fill", pointSize: 15)
    stackIcon.contentTintColor = .systemGreen
    header.addArrangedSubview(stackIcon)
    let title = label(
      WorkflowText.value("Paste Queue", "粘贴队列"), size: 15, weight: .semibold,
      identifier: "PasteQueueCompletionTitle")
    header.addArrangedSubview(title)
    header.addArrangedSubview(NSView())
    root.addArrangedSubview(header)
    let topSeparator = separator(identifier: "PasteQueueCompletionTopSeparator")
    root.addArrangedSubview(topSeparator)

    let body = NSStackView()
    body.orientation = .vertical
    body.alignment = .centerX
    body.spacing = 6
    body.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 15, right: 18)
    let checkCircle = QueueCompletionCheckView()
    body.addArrangedSubview(checkCircle)
    NSLayoutConstraint.activate([
      checkCircle.widthAnchor.constraint(equalToConstant: 44),
      checkCircle.heightAnchor.constraint(equalToConstant: 44),
    ])
    let message = label(
      WorkflowText.value("Queue complete", "本次队列已完成"), size: 15, weight: .semibold,
      identifier: "PasteQueueCompletionMessage")
    message.alignment = .center
    body.addArrangedSubview(message)
    let detail = label(
      WorkflowText.value(
        "No items remain in the queue.",
        "队列现在为空，可以继续正常粘贴。"),
      size: 12, weight: .regular, identifier: "PasteQueueCompletionDetail")
    detail.textColor = .secondaryLabelColor
    detail.alignment = .center
    detail.maximumNumberOfLines = 2
    detail.lineBreakMode = .byWordWrapping
    body.addArrangedSubview(detail)
    root.addArrangedSubview(body)
    let bottomSeparator = separator(identifier: "PasteQueueCompletionBottomSeparator")
    root.addArrangedSubview(bottomSeparator)

    let footer = NSStackView()
    footer.orientation = .horizontal
    footer.alignment = .centerY
    footer.spacing = 7
    footer.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
    let footerCheck = symbolView("checkmark", pointSize: 11)
    footerCheck.contentTintColor = .systemGreen
    footer.addArrangedSubview(footerCheck)
    let restored = label(
      WorkflowText.value("Normal system ⌘V restored", "系统普通 ⌘V 已恢复"), size: 12,
      weight: .medium, identifier: "PasteQueueCompletionSystemPaste")
    restored.textColor = .systemGreen
    footer.addArrangedSubview(restored)
    footer.addArrangedSubview(NSView())
    root.addArrangedSubview(footer)

    NSLayoutConstraint.activate([
      root.leadingAnchor.constraint(equalTo: background.leadingAnchor),
      root.trailingAnchor.constraint(equalTo: background.trailingAnchor),
      root.topAnchor.constraint(equalTo: background.topAnchor),
      root.bottomAnchor.constraint(equalTo: background.bottomAnchor),
      header.widthAnchor.constraint(equalTo: root.widthAnchor),
      header.heightAnchor.constraint(equalToConstant: 49),
      topSeparator.widthAnchor.constraint(equalTo: root.widthAnchor),
      body.widthAnchor.constraint(equalTo: root.widthAnchor),
      body.heightAnchor.constraint(equalToConstant: 149),
      checkCircle.centerXAnchor.constraint(equalTo: background.centerXAnchor),
      message.centerXAnchor.constraint(equalTo: background.centerXAnchor),
      detail.centerXAnchor.constraint(equalTo: background.centerXAnchor),
      bottomSeparator.widthAnchor.constraint(equalTo: root.widthAnchor),
      footer.widthAnchor.constraint(equalTo: root.widthAnchor),
      footer.heightAnchor.constraint(equalToConstant: 46),
    ])
    return background
  }

  private func symbolView(_ name: String, pointSize: CGFloat) -> NSImageView {
    let view = NSImageView(
      image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
    view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
    view.setAccessibilityElement(false)
    return view
  }

  private func separator(identifier: String) -> NSBox {
    let separator = NSBox()
    separator.boxType = .separator
    separator.setAccessibilityIdentifier(identifier)
    separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
    return separator
  }

  private func label(
    _ text: String, size: CGFloat, weight: NSFont.Weight, identifier: String
  ) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: size, weight: weight)
    field.setAccessibilityIdentifier(identifier)
    field.setAccessibilityLabel(text)
    return field
  }
}

@MainActor
private final class QueueCompletionCheckView: NSView {
  private let check = NSImageView(
    image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) ?? NSImage())

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = 22
    layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.14).cgColor
    layer?.borderColor = NSColor.systemGreen.withAlphaComponent(0.28).cgColor
    layer?.borderWidth = 1
    check.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
    check.contentTintColor = .systemGreen
    check.translatesAutoresizingMaskIntoConstraints = false
    check.setAccessibilityElement(false)
    addSubview(check)
    NSLayoutConstraint.activate([
      check.centerXAnchor.constraint(equalTo: centerXAnchor),
      check.centerYAnchor.constraint(equalTo: centerYAnchor),
      check.widthAnchor.constraint(equalToConstant: 22),
      check.heightAnchor.constraint(equalToConstant: 22),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
private final class ClosureMenuItem: NSMenuItem {
  private let closure: @MainActor () -> Void
  init(title: String, closure: @escaping @MainActor () -> Void) {
    self.closure = closure
    super.init(title: title, action: #selector(runClosure), keyEquivalent: "")
    target = self
  }
  required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  @objc private func runClosure() { closure() }
}

@MainActor
private final class QueueRowButton: NSButton {
  var recordTarget: (() -> PasteTarget?)?
  var activate: ((PasteTarget?) -> Void)?
  var reorder: ((NSPoint) -> Void)?

  init(entry: PasteQueueEntry, index: Int, count: Int, isNext: Bool) {
    super.init(frame: .zero)
    title = ""
    isBordered = false
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.borderWidth = isNext ? 1 : 0.5
    layer?.borderColor =
      isNext ? NSColor.systemBlue.withAlphaComponent(0.75).cgColor : NSColor.separatorColor.cgColor
    layer?.backgroundColor =
      NSColor.controlBackgroundColor.withAlphaComponent(isNext ? 0.72 : 0.46).cgColor
    setButtonType(.momentaryChange)
    target = self
    action = #selector(activateFromAccessibility)
    setAccessibilityIdentifier("PasteQueueEntry-\(entry.id.uuidString)")
    setAccessibilityLabel(
      "\(entry.displayTitle), \(String(describing: entry.expectedKind)), item \(index + 1) of \(count), "
        + (isNext ? "next" : "queued"))
    toolTip = WorkflowText.value(
      "Click to paste \(entry.displayTitle)", "点击粘贴 \(entry.displayTitle)")

    let row = NSStackView()
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 9
    row.translatesAutoresizingMaskIntoConstraints = false
    let grip = QueueGripView()
    row.addArrangedSubview(grip)
    let number = CapsuleLabel()
    number.stringValue = "\(index + 1)"
    number.fillColor = isNext ? .systemBlue : .quaternaryLabelColor
    number.textColor = isNext ? .white : .secondaryLabelColor
    row.addArrangedSubview(number)
    let text = NSStackView()
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = 2
    let title = NSTextField(labelWithString: entry.displayTitle)
    title.font = .systemFont(ofSize: 12.5, weight: isNext ? .semibold : .medium)
    title.lineBreakMode = .byTruncatingTail
    text.addArrangedSubview(title)
    let fallbackSubtitle =
      entry.expectedMemoKind == .promptTemplate
      ? WorkflowText.value("Prompt template · fill before pasting", "提示词模板 · 填写后粘贴")
      : kindName(entry.expectedKind)
    let subtitle = NSTextField(labelWithString: entry.displaySubtitle ?? fallbackSubtitle)
    subtitle.font = .systemFont(ofSize: 10.5)
    subtitle.textColor = .secondaryLabelColor
    subtitle.lineBreakMode = .byTruncatingTail
    text.addArrangedSubview(subtitle)
    row.addArrangedSubview(text)
    text.setContentHuggingPriority(.defaultLow, for: .horizontal)
    text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let iconName =
      entry.expectedMemoKind == .promptTemplate ? "text.badge.star" : kindSymbol(entry.expectedKind)
    let icon = NSImageView(
      image: NSImage(systemSymbolName: iconName, accessibilityDescription: nil) ?? NSImage())
    icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
    icon.contentTintColor =
      entry.expectedMemoKind == .promptTemplate ? .systemPurple : .secondaryLabelColor
    icon.setContentHuggingPriority(.required, for: .horizontal)
    icon.setContentCompressionResistancePriority(.required, for: .horizontal)
    icon.translatesAutoresizingMaskIntoConstraints = false
    addSubview(icon)
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      row.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -9),
      row.centerYAnchor.constraint(equalTo: centerYAnchor),
      icon.widthAnchor.constraint(equalToConstant: 18),
      icon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      icon.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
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
      if dragged { reorder?(next.locationInWindow) } else if inside { activate?(target) }
      return
    }
  }
  override func rightMouseDown(with event: NSEvent) {
    if let menu { NSMenu.popUpContextMenu(menu, with: event, for: self) }
  }
  @objc private func activateFromAccessibility() { activate?(recordTarget?()) }
}

@MainActor
private final class QueueNextCard: NSView {
  private let titleLabel = NSTextField(labelWithString: "")
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.15).cgColor
    layer?.borderWidth = 1
    layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.45).cgColor
    let row = NSStackView()
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 7
    row.translatesAutoresizingMaskIntoConstraints = false
    let label = NSTextField(labelWithString: WorkflowText.value("NEXT", "下一项"))
    label.font = .systemFont(ofSize: 9.5, weight: .bold)
    label.textColor = .systemBlue
    row.addArrangedSubview(label)
    titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
    titleLabel.lineBreakMode = .byTruncatingTail
    row.addArrangedSubview(titleLabel)
    row.addArrangedSubview(NSView())
    let shortcut = CapsuleLabel()
    shortcut.stringValue = "⌘V"
    row.addArrangedSubview(shortcut)
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      row.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  func configure(title: String) { titleLabel.stringValue = title }
}

@MainActor
private final class QueueRecoveryAlertView: NSView {
  private let titleLabel = NSTextField(labelWithString: "")
  private let messageLabel = NSTextField(wrappingLabelWithString: "")
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = 9
    layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.10).cgColor
    layer?.borderWidth = 1
    layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.42).cgColor
    let icon = NSImageView(
      image: NSImage(
        systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        ?? NSImage())
    icon.contentTintColor = .systemOrange
    let text = NSStackView()
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = 3
    titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
    messageLabel.font = .systemFont(ofSize: 10.5)
    messageLabel.textColor = .secondaryLabelColor
    messageLabel.maximumNumberOfLines = 3
    text.addArrangedSubview(titleLabel)
    text.addArrangedSubview(messageLabel)
    let row = NSStackView(views: [icon, text])
    row.orientation = .horizontal
    row.alignment = .top
    row.spacing = 9
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  func configure(title: String, titleIdentifier: String? = nil, message: String) {
    titleLabel.setAccessibilityIdentifier(titleIdentifier ?? "PasteQueueRecoveryTitle")
    titleLabel.stringValue = title
    messageLabel.stringValue = message
  }
}

@MainActor
private final class QueueEmptyStateView: NSView {
  private let titleLabel = NSTextField(labelWithString: "")
  private let messageLabel = NSTextField(wrappingLabelWithString: "")
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    let icon = NSImageView(
      image: NSImage(systemSymbolName: "tray.fill", accessibilityDescription: nil) ?? NSImage())
    icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .medium)
    icon.contentTintColor = .secondaryLabelColor
    titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
    titleLabel.alignment = .center
    messageLabel.font = .systemFont(ofSize: 11)
    messageLabel.textColor = .secondaryLabelColor
    messageLabel.alignment = .center
    messageLabel.maximumNumberOfLines = 3
    let stack = NSStackView(views: [icon, titleLabel, messageLabel])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 30),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -30),
    ])
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  func configure(title: String, message: String) {
    titleLabel.stringValue = title
    messageLabel.stringValue = message
  }
}

@MainActor
private final class QueueCommandReviewView: NSView {
  var onConfirm: (() -> Void)?
  var onCancel: (() -> Void)?
  var command: String {
    get { text.string }
    set { text.string = newValue }
  }
  private let text = NSTextView()
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    setAccessibilityIdentifier("PasteQueueCommandReview")
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 9
    stack.translatesAutoresizingMaskIntoConstraints = false
    let title = NSTextField(
      labelWithString: WorkflowText.value("Confirm Terminal paste", "确认粘贴到终端"))
    title.font = .systemFont(ofSize: 14, weight: .semibold)
    title.alignment = .left
    stack.addArrangedSubview(title)
    let summary = NSTextField(
      wrappingLabelWithString: WorkflowText.value(
        "Review the complete text below. Keeptide sends paste only and never presses Return.",
        "请检查下面的完整文本。Keeptide 只发送粘贴，不会按下回车。"))
    summary.font = .systemFont(ofSize: 10.5)
    summary.textColor = .secondaryLabelColor
    summary.alignment = .left
    stack.addArrangedSubview(summary)
    text.isEditable = false
    text.isSelectable = true
    text.alignment = .left
    text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    text.drawsBackground = false
    text.textColor = .labelColor
    text.textContainerInset = NSSize(width: 12, height: 11)
    let scroll = NSScrollView()
    scroll.documentView = text
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = true
    scroll.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.08)
    scroll.borderType = .lineBorder
    scroll.wantsLayer = true
    scroll.layer?.cornerRadius = 7
    scroll.layer?.masksToBounds = true
    scroll.setAccessibilityIdentifier("PasteQueueCommandReviewText")
    stack.addArrangedSubview(scroll)
    scroll.heightAnchor.constraint(equalToConstant: 174).isActive = true
    let safety = NSTextField(
      wrappingLabelWithString: WorkflowText.value(
        "Two or more lines require this confirmation. Control and invisible characters are also shown before paste.",
        "两行及以上文本需要确认；控制字符和不可见字符也会在粘贴前显示。"))
    safety.font = .systemFont(ofSize: 10.5)
    safety.textColor = .secondaryLabelColor
    safety.alignment = .left
    stack.addArrangedSubview(safety)
    let buttons = NSStackView()
    buttons.orientation = .horizontal
    buttons.spacing = 8
    buttons.addArrangedSubview(NSView())
    let cancel = ClosureButton(title: WorkflowText.value("Cancel", "取消")) { [weak self] in
      self?.onCancel?()
    }
    cancel.keyEquivalent = "\u{1b}"
    cancel.setAccessibilityIdentifier("PasteQueueCommandCancel")
    buttons.addArrangedSubview(cancel)
    let confirm = ClosureButton(title: WorkflowText.value("Paste  ⌘↩", "确认粘贴  ⌘↩")) { [weak self] in
      self?.onConfirm?()
    }
    confirm.keyEquivalent = "\r"
    confirm.keyEquivalentModifierMask = .command
    confirm.bezelColor = .systemBlue
    confirm.setAccessibilityIdentifier("PasteQueueCommandConfirm")
    buttons.addArrangedSubview(confirm)
    stack.addArrangedSubview(buttons)
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
      title.widthAnchor.constraint(equalTo: stack.widthAnchor),
      summary.widthAnchor.constraint(equalTo: stack.widthAnchor),
      scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
      safety.widthAnchor.constraint(equalTo: stack.widthAnchor),
      buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
private final class ClosureButton: NSButton {
  private let closure: @MainActor () -> Void
  init(title: String, closure: @escaping @MainActor () -> Void) {
    self.closure = closure
    super.init(frame: .zero)
    self.title = title
    bezelStyle = .rounded
    target = self
    action = #selector(runClosure)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  @objc private func runClosure() { closure() }
}

@MainActor
private final class QueueGripView: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    translatesAutoresizingMaskIntoConstraints = false
    widthAnchor.constraint(equalToConstant: 8).isActive = true
    heightAnchor.constraint(equalToConstant: 16).isActive = true
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    NSColor.tertiaryLabelColor.setFill()
    for column in 0..<2 {
      for row in 0..<3 {
        let dot = NSRect(x: CGFloat(column) * 5, y: CGFloat(row) * 5 + 1, width: 2, height: 2)
        NSBezierPath(ovalIn: dot).fill()
      }
    }
  }
}

@MainActor
private final class CapsuleLabel: NSTextField {
  var fillColor: NSColor = .quaternaryLabelColor {
    didSet { layer?.backgroundColor = fillColor.cgColor }
  }
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    isEditable = false
    isSelectable = false
    isBordered = false
    drawsBackground = false
    alignment = .center
    font = .systemFont(ofSize: 10, weight: .semibold)
    wantsLayer = true
    layer?.cornerRadius = 7
    layer?.backgroundColor = fillColor.cgColor
    translatesAutoresizingMaskIntoConstraints = false
    widthAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
    heightAnchor.constraint(equalToConstant: 18).isActive = true
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
private final class QueuePanelBackgroundView: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    updateBackground()
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateBackground()
  }
  private func updateBackground() { layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
}

@MainActor
private final class QueueHeaderStackView: NSStackView {
  // The full-size content view covers AppKit's normal title bar. Explicitly
  // expose the header's non-control area as a native window drag handle.
  override var mouseDownCanMoveWindow: Bool { true }
}

@MainActor
private final class QueueDragHandleView: NSButton {
  private let dragTracker = QueueWindowDragTracker()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    title = ""
    isBordered = false
    focusRingType = .none
    setAccessibilityLabel(WorkflowText.value("Move Paste Queue", "移动粘贴队列"))
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var mouseDownCanMoveWindow: Bool { false }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    dragTracker.mouseDown(event, in: window)
  }

  override func mouseDragged(with event: NSEvent) {
    dragTracker.mouseDragged(event, in: window)
  }

  override func mouseUp(with event: NSEvent) {
    dragTracker.mouseUp()
  }
}

@MainActor
private final class QueueDragTitleField: NSTextField {
  private let dragTracker = QueueWindowDragTracker()

  override var mouseDownCanMoveWindow: Bool { false }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    dragTracker.mouseDown(event, in: window)
  }

  override func mouseDragged(with event: NSEvent) {
    dragTracker.mouseDragged(event, in: window)
  }

  override func mouseUp(with event: NSEvent) {
    dragTracker.mouseUp()
  }
}

@MainActor
private final class QueueWindowDragTracker {
  private var windowOrigin: NSPoint?
  private var pointerOrigin: NSPoint?

  func mouseDown(_ event: NSEvent, in window: NSWindow?) {
    guard let window else { return }
    windowOrigin = window.frame.origin
    pointerOrigin = window.convertPoint(toScreen: event.locationInWindow)
  }

  func mouseDragged(_ event: NSEvent, in window: NSWindow?) {
    guard let window, let windowOrigin, let pointerOrigin else { return }
    let pointer = window.convertPoint(toScreen: event.locationInWindow)
    window.setFrameOrigin(
      NSPoint(
        x: windowOrigin.x + pointer.x - pointerOrigin.x,
        y: windowOrigin.y + pointer.y - pointerOrigin.y
      ))
  }

  func mouseUp() {
    windowOrigin = nil
    pointerOrigin = nil
  }
}

private func kindName(_ kind: ContentKind) -> String {
  switch kind {
  case .text: WorkflowText.value("Text", "文本")
  case .image: WorkflowText.value("Image", "图片")
  case .file: WorkflowText.value("File", "文件")
  case .url: WorkflowText.value("Link", "链接")
  case .other: WorkflowText.value("Content", "内容")
  }
}

private func kindSymbol(_ kind: ContentKind) -> String {
  switch kind {
  case .text: "text.alignleft"
  case .image: "photo"
  case .file: "doc"
  case .url: "link"
  case .other: "doc.on.clipboard"
  }
}
