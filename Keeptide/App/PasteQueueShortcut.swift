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

struct QueueShortcutRegistration {
    var register: (UInt32, UInt32, inout EventHotKeyRef?) -> OSStatus
    var unregister: (EventHotKeyRef) -> Void

    static func system() -> Self {
        Self(
            register: { keyCode, registrationID, reference in
                RegisterEventHotKey(
                    keyCode,
                    UInt32(cmdKey),
                    EventHotKeyID(signature: 0x4b515556, id: registrationID), // KQUV
                    GetApplicationEventTarget(),
                    OptionBits(kEventHotKeyExclusive),
                    &reference
                )
            },
            unregister: { UnregisterEventHotKey($0) }
        )
    }
}

enum QueueShortcutStop: Equatable {
    case servicesUnavailable
    case queueWindowHidden
    case queueEmpty
    case keeptideActive
    case queueUnavailable
    case delivery(DirectPasteFallback, target: PasteTarget?)
    case inputSourceUnavailable
}

enum QueueShortcutDecision: Equatable {
    case stop(QueueShortcutStop)
    case register(keyCode: UInt32, target: PasteTarget)
}

struct QueueShortcutEligibility {
    static func decide(
        servicesAvailable: Bool,
        windowVisible: Bool,
        hasEntries: Bool,
        phase: PasteQueuePhase,
        applicationIsEditing: () -> Bool,
        delivery: () -> (target: PasteTarget?, fallback: DirectPasteFallback?),
        semanticV: () -> UInt32?
    ) -> QueueShortcutDecision {
        guard servicesAvailable else { return .stop(.servicesUnavailable) }
        guard hasEntries else { return .stop(.queueEmpty) }
        guard windowVisible else { return .stop(.queueWindowHidden) }
        guard !applicationIsEditing() else { return .stop(.keeptideActive) }
        switch phase {
        case .active, .using:
            break
        case .awaitingConfirmation, .inactive, .paused:
            return .stop(.queueUnavailable)
        }
        let delivery = delivery()
        if let fallback = delivery.fallback { return .stop(.delivery(fallback, target: delivery.target)) }
        guard let target = delivery.target else { return .stop(.delivery(.noTarget, target: nil)) }
        guard let keyCode = semanticV() else { return .stop(.inputSourceUnavailable) }
        return .register(keyCode: keyCode, target: target)
    }
}

/// Owns the Carbon handle and the physical gesture paired with it so every stop path releases both together.
@MainActor
final class QueueShortcutBinding {
    private let registration: QueueShortcutRegistration
    private var reference: EventHotKeyRef?
    private var nextRegistrationID: UInt32 = 0
    private(set) var registrationID: UInt32?
    private(set) var registeredKey: UInt32?
    private var registeredTarget: PasteTarget?
    private(set) var lastRegistrationStatus: OSStatus?
    let keys = QueueShortcutKeys()

    init(registration: QueueShortcutRegistration = .system()) {
        self.registration = registration
    }

    var isRegistered: Bool { reference != nil }

    @discardableResult
    func apply(_ decision: QueueShortcutDecision) -> Bool {
        switch decision {
        case .stop:
            clear()
            return false
        case .register(let keyCode, let target):
            return update(key: keyCode, target: target)
        }
    }

    /// A callback already pending in Carbon belongs to the registration that generated it, even if the same
    /// physical key is now registered for another window. Recheck before both edges while the handle still matches.
    func target(forEvent eventID: UInt32, refreshing refresh: () -> Void) -> PasteTarget? {
        guard registrationID == eventID else { return nil }
        refresh()
        return registrationID == eventID ? registeredTarget : nil
    }

    private func update(key: UInt32, target: PasteTarget) -> Bool {
        if reference != nil, registeredKey == key, registeredTarget == target { return true }
        clear()
        nextRegistrationID &+= 1
        var replacement: EventHotKeyRef?
        let status = registration.register(key, nextRegistrationID, &replacement)
        guard status == noErr, let replacement else {
            lastRegistrationStatus = status == noErr ? OSStatus(paramErr) : status
            return false
        }
        reference = replacement
        registrationID = nextRegistrationID
        registeredKey = key
        registeredTarget = target
        lastRegistrationStatus = nil
        return true
    }

    func clear() {
        if let reference { registration.unregister(reference) }
        reference = nil
        registrationID = nil
        registeredKey = nil
        registeredTarget = nil
        keys.cancel()
    }
}

/// The signed QA run exercises just this Carbon hot key. There is no keyboard event monitor.
@MainActor
final class PasteQueueShortcut: NSObject {
    enum BindingStatus: Equatable {
        case servicesUnavailable
        case queueEmpty
        case keeptideActive
        case permissionRequired
        case targetUnavailable
        case deliveryUnavailable(target: PasteTarget)
        case inputSourceUnavailable
        case queueUnavailable
        case registrationFailed(OSStatus)
        case registered(target: PasteTarget)
    }

    private weak var session: CaptureSession?
    private var handler: EventHandlerRef?
    private var attachedQueue: PasteQueueSession?
    private let binding: QueueShortcutBinding
    private var submitted = [QueueShortcutStroke]()
    private var running: QueueShortcutStroke?
    private var notificationCenters: [NotificationCenter] = []
    private(set) var bindingStatus: BindingStatus = .servicesUnavailable
    var onBindingStatusChange: ((BindingStatus) -> Void)? {
        didSet { onBindingStatusChange?(bindingStatus) }
    }

    init(session: CaptureSession, registration: QueueShortcutRegistration = .system()) {
        self.session = session
        binding = QueueShortcutBinding(registration: registration)
        super.init()
        var types = [UInt32(kEventHotKeyPressed), UInt32(kEventHotKeyReleased)].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: $0)
        }
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                                    nil, &id) == noErr, id.signature == 0x4b515556 else {
                return OSStatus(eventNotHandledErr)
            }
            let receiver = Unmanaged<PasteQueueShortcut>.fromOpaque(context).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { receiver.handle(pressed: pressed, registrationID: id.id) }
            return noErr
        }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return }
        let desktop = NSWorkspace.shared.notificationCenter
        let local = NotificationCenter.default
        let input = DistributedNotificationCenter.default()
        notificationCenters = [desktop, local, input]
        desktop.addObserver(self, selector: #selector(refresh), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        desktop.addObserver(self, selector: #selector(refresh), name: NSWorkspace.didHideApplicationNotification, object: nil)
        desktop.addObserver(self, selector: #selector(refresh), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        desktop.addObserver(self, selector: #selector(refresh), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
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
        session?.pasteService?.isQueueShortcutRegistered = { [weak self] in
            self?.binding.isRegistered == true
        }
        refresh()
    }

    isolated deinit {
        clearBinding()
        if let handler { RemoveEventHandler(handler) }
        for center in notificationCenters { center.removeObserver(self) }
    }

    @objc private func refresh() {
        let queue = attachedQueue
        let paste = session?.pasteService
        let decision = QueueShortcutEligibility.decide(
            servicesAvailable: handler != nil && queue != nil && paste != nil,
            windowVisible: queue?.isWindowVisible() == true,
            hasEntries: queue?.entries.isEmpty == false,
            phase: queue?.phase ?? .inactive,
            applicationIsEditing: { NSApp.keyWindow != nil || NSApp.isActive },
            delivery: {
                guard let paste else { return (nil, .noTarget) }
                // Resolve the front target once. The fallback and diagnostic status use this same snapshot.
                let target = paste.currentExternalTarget()
                return (target, paste.queueShortcutFallback(for: target))
            },
            semanticV: ShortcutKeyResolver.currentCommandV
        )
        let oldRegistration = binding.registrationID
        _ = binding.apply(decision)
        if oldRegistration != binding.registrationID || !binding.isRegistered { submitted.removeAll() }
        setBindingStatus(status(for: decision))
    }

    private func status(for decision: QueueShortcutDecision) -> BindingStatus {
        switch decision {
        case .stop(.servicesUnavailable):
            return .servicesUnavailable
        case .stop(.queueWindowHidden):
            return .queueUnavailable
        case .stop(.queueEmpty):
            return .queueEmpty
        case .stop(.keeptideActive):
            return .keeptideActive
        case .stop(.queueUnavailable):
            return .queueUnavailable
        case .stop(.inputSourceUnavailable):
            return .inputSourceUnavailable
        case .stop(.delivery(.notPermitted, _)):
            return .permissionRequired
        case .stop(.delivery(.noTarget, _)):
            return .targetUnavailable
        case .stop(.delivery(_, let target)):
            return target.map(BindingStatus.deliveryUnavailable(target:)) ?? .targetUnavailable
        case .register(_, let target):
            return binding.isRegistered
                ? .registered(target: target)
                : .registrationFailed(binding.lastRegistrationStatus ?? OSStatus(-1))
        }
    }

    private func setBindingStatus(_ status: BindingStatus) {
        guard bindingStatus != status else { return }
        bindingStatus = status
        onBindingStatusChange?(status)
    }

    private func clearBinding() {
        binding.clear()
        submitted.removeAll()
    }

    private func handle(pressed: Bool, registrationID: UInt32) {
        guard let target = binding.target(forEvent: registrationID, refreshing: refresh),
              let queue = attachedQueue else { return }
        if pressed {
            var reserved = Set(submitted.map(\.entryID))
            if let running { reserved.insert(running.entryID) }
            if case .using(let entryID, _) = queue.phase { reserved.insert(entryID) }
            guard let first = queue.visibleEntries.first(where: { !reserved.contains($0.id) }) else { return }
            binding.keys.press(entryID: first.id, target: target)
        } else if let stroke = binding.keys.release() {
            submitted.append(stroke)
            drain()
        }
    }

    private func drain() {
        guard running == nil, !submitted.isEmpty, let registrationID = binding.registrationID, let queue = attachedQueue,
              queue.canTakeNext, let coordinator = session?.pasteQueueCoordinator else { return }
        let stroke = submitted.removeFirst()
        guard queue.nextEntry?.id == stroke.entryID else { submitted.removeAll(); return }
        running = stroke
        Task { @MainActor [weak self, weak queue] in
            guard let self else { return }
            if self.attachedQueue === queue, queue?.nextEntry?.id == stroke.entryID,
               let target = self.binding.target(forEvent: registrationID, refreshing: self.refresh), target == stroke.target {
                await coordinator.take(entryID: stroke.entryID, action: .paste, target: target)
            }
            self.running = nil
            self.refresh()
            self.drain()
        }
    }
}
