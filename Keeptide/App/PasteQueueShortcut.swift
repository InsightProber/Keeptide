import AppKit
import Carbon

struct QueueShortcutStroke: Equatable {
    let entryID: UUID
    let target: PasteTarget?
}

/// Each physical down/up pair names the row and window observed on the first down.
@MainActor
final class QueueShortcutKeys {
    private var held: QueueShortcutStroke?

    func press(entryID: UUID, target: PasteTarget?) {
        guard held == nil else { return }
        held = QueueShortcutStroke(entryID: entryID, target: target)
    }

    func release() -> QueueShortcutStroke? {
        defer { held = nil }
        return held
    }

    func cancel() { held = nil }
}

/// The signed QA run exercises just this Carbon hot key. There is no keyboard event monitor.
@MainActor
final class PasteQueueShortcut: NSObject {
    private weak var session: CaptureSession?
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var registeredKey: UInt32?
    private var attachedQueue: PasteQueueSession?
    private let keys = QueueShortcutKeys()
    private var submitted = [QueueShortcutStroke]()
    private var running: QueueShortcutStroke?
    private static let signature: OSType = 0x4b515556 // KQUV
    private var notificationCenters: [NotificationCenter] = []

    init(session: CaptureSession) {
        self.session = session
        super.init()
        var types = [UInt32(kEventHotKeyPressed), UInt32(kEventHotKeyReleased)].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: $0)
        }
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                                    nil, &id) == noErr, id.signature == 0x4b515556, id.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            let receiver = Unmanaged<PasteQueueShortcut>.fromOpaque(context).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { receiver.handle(pressed: pressed) }
            return noErr
        }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return }
        let desktop = NSWorkspace.shared.notificationCenter
        let local = NotificationCenter.default
        let input = DistributedNotificationCenter.default()
        notificationCenters = [desktop, local, input]
        desktop.addObserver(self, selector: #selector(refresh), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            local.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        input.addObserver(self, selector: #selector(refresh),
                          name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil)
        reconnect()
    }

    func reconnect() {
        clearBinding()
        attachedQueue?.shortcutStateChanged = nil
        attachedQueue = session?.pasteQueue
        attachedQueue?.shortcutStateChanged = { [weak self] in self?.refresh() }
        session?.pasteService?.usesQueueShortcutDelivery = attachedQueue != nil
        refresh()
    }

    isolated deinit {
        clearBinding()
        if let handler { RemoveEventHandler(handler) }
        for center in notificationCenters { center.removeObserver(self) }
    }

    @objc private func refresh() {
        guard handler != nil, let queue = attachedQueue, !queue.entries.isEmpty,
              NSApp.keyWindow == nil, !NSApp.isActive,
              let paste = session?.pasteService, paste.queueShortcutCanSend,
              let key = ShortcutKeyResolver.currentCommandV() else {
            clearBinding(); return
        }
        switch queue.phase {
        case .using:
            // Keep the physical chord out of the target while a read is pending. A key window (including a fill
            // form) or a confirmation always gives normal editing back above or below.
            break
        case .active: break
        case .awaitingConfirmation, .inactive, .paused:
            clearBinding(); return
        }
        guard registeredKey != key else { return }
        clearBinding()
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(key, UInt32(cmdKey), EventHotKeyID(signature: Self.signature, id: 1),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        if status == noErr, let ref {
            registration = ref
            registeredKey = key
        }
    }

    private func clearBinding() {
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        registeredKey = nil
        keys.cancel()
        submitted.removeAll()
    }

    private func handle(pressed: Bool) {
        guard registration != nil, let queue = attachedQueue, let paste = session?.pasteService else { return }
        if pressed {
            var reserved = Set(submitted.map(\.entryID))
            if let running { reserved.insert(running.entryID) }
            if case .using(let entryID, _) = queue.phase { reserved.insert(entryID) }
            guard let first = queue.visibleEntries.first(where: { !reserved.contains($0.id) }) else { return }
            keys.press(entryID: first.id, target: paste.currentExternalTarget())
        } else if let stroke = keys.release() {
            submitted.append(stroke)
            drain()
        }
    }

    private func drain() {
        guard running == nil, !submitted.isEmpty, let queue = attachedQueue,
              queue.canTakeNext, let coordinator = session?.pasteQueueCoordinator else { return }
        let stroke = submitted.removeFirst()
        guard queue.nextEntry?.id == stroke.entryID else { submitted.removeAll(); return }
        running = stroke
        Task { @MainActor [weak self, weak queue] in
            guard let self else { return }
            if self.registration != nil, self.attachedQueue === queue, queue?.nextEntry?.id == stroke.entryID {
                await coordinator.take(entryID: stroke.entryID, action: .paste, target: stroke.target)
            }
            self.running = nil
            self.refresh()
            self.drain()
        }
    }
}
