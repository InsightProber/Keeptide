import Foundation
import Observation

enum PasteQueueOrder: Equatable, Sendable {
    case firstInFirstOut
    case lastInFirstOut
}

enum PasteQueueEntrySource: Equatable, Sendable {
    case manual
    case captured(observationGeneration: UInt64)
}

struct PasteQueueEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let storeIdentity: StoreIdentity
    let ref: ContentRef
    let expectedKind: ContentKind
    let expectedMemoKind: MemoKind?
    let memoFingerprint: Data?
    let displayTitle: String
    let displaySubtitle: String?
    let source: PasteQueueEntrySource
    let addedAt: Date

    init(id: UUID = UUID(), storeIdentity: StoreIdentity, ref: ContentRef, expectedKind: ContentKind,
         expectedMemoKind: MemoKind? = nil, memoFingerprint: Data? = nil,
         displayTitle: String = "Paste Queue Item", displaySubtitle: String? = nil, source: PasteQueueEntrySource, addedAt: Date = Date()) {
        self.id = id
        self.storeIdentity = storeIdentity
        self.ref = ref
        self.expectedKind = expectedKind
        self.expectedMemoKind = expectedMemoKind
        self.memoFingerprint = memoFingerprint
        self.displayTitle = displayTitle
        // Keep a bounded one-line preview alongside the entry. Delivery always resolves its original reference.
        let excerpt = displaySubtitle.map { String($0.prefix(160)).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        self.displaySubtitle = excerpt.flatMap { $0.isEmpty || $0 == displayTitle ? nil : $0 }
        self.source = source
        self.addedAt = addedAt
    }
}

enum PasteQueueAction: Equatable, Sendable {
    case paste
    case copy
}

struct PasteQueueUse: Equatable, Sendable {
    let id: UUID
    let entryID: UUID
    let storeIdentity: StoreIdentity
    let ref: ContentRef
    let action: PasteQueueAction
    let target: PasteTarget?
    let queueGeneration: UInt64
}

enum PasteQueuePauseReason: Equatable, Sendable {
    case copiedInstead(DirectPasteFallback)
    case refused(PasteRefusal)
}

enum PasteQueuePhase: Equatable, Sendable {
    case inactive
    case active
    case using(entryID: UUID, useID: UUID)
    case awaitingConfirmation(entryID: UUID, useID: UUID)
    case paused(PasteQueuePauseReason, entryID: UUID)
}

@MainActor @Observable
final class PasteQueueSession {
    private struct Removal: Equatable {
        let entry: PasteQueueEntry
        let beforeID: UUID?
        let afterID: UUID?
    }

    let storeIdentity: StoreIdentity
    private(set) var entries: [PasteQueueEntry] = [] { didSet { shortcutStateChanged?() } }
    private(set) var phase: PasteQueuePhase = .inactive { didSet { shortcutStateChanged?() } }
    @ObservationIgnored var shortcutStateChanged: (() -> Void)?
    @ObservationIgnored var isWindowVisible: @MainActor () -> Bool
    @ObservationIgnored var willStartCollecting: (() -> Void)?
    private(set) var generation: UInt64 = 0
    /// Changes only when this queue session ends. Async add requests can survive unrelated entry changes while
    /// still being rejected after the queue is cleared, completed, or explicitly closed.
    private(set) var requestGeneration: UInt64 = 0
    private(set) var collectionGeneration: UInt64 = 0
    private(set) var isCollecting = false
    var order: PasteQueueOrder = .firstInFirstOut
    @ObservationIgnored private var activeUse: PasteQueueUse?
    @ObservationIgnored private var undoRemoval: Removal?
    @ObservationIgnored private var undoClear: [PasteQueueEntry]?
    @ObservationIgnored var onStop: (() -> Void)?

    init(storeIdentity: StoreIdentity, isWindowVisible: @escaping @MainActor () -> Bool = { false }) {
        self.storeIdentity = storeIdentity
        self.isWindowVisible = isWindowVisible
    }

    var visibleEntries: [PasteQueueEntry] {
        order == .firstInFirstOut ? entries : entries.reversed()
    }

    var nextEntry: PasteQueueEntry? { visibleEntries.first }
    var isActive: Bool { phase != .inactive }
    var canTakeNext: Bool {
        guard isWindowVisible(), nextEntry != nil, case .active = phase else { return false }
        return true
    }
    var captureObservationGeneration: UInt64? { isCollecting && isWindowVisible() ? collectionGeneration : nil }

    @discardableResult
    func startCollecting() -> UInt64 {
        guard isWindowVisible() else { return collectionGeneration }
        willStartCollecting?()
        isCollecting = true
        collectionGeneration &+= 1
        if phase == .inactive { phase = .active }
        return collectionGeneration
    }

    func pauseCollecting() {
        guard isCollecting else { return }
        isCollecting = false
        collectionGeneration &+= 1
    }

    func acceptsCapture(observationGeneration: UInt64) -> Bool {
        captureObservationGeneration == observationGeneration
    }

    func acceptsRequest(generation: UInt64) -> Bool {
        isWindowVisible() && generation == requestGeneration
    }

    func enqueue(_ entry: PasteQueueEntry) {
        guard isWindowVisible(), entry.storeIdentity == storeIdentity else { return }
        entries.append(entry)
        undoRemoval = nil
        undoClear = nil
        generation &+= 1
        if phase == .inactive { phase = .active }
    }

    func moveVisibleEntry(from source: Int, to destination: Int) {
        guard activeUse == nil else { return }
        var visible = visibleEntries
        guard visible.indices.contains(source), destination >= 0, destination <= visible.count else { return }
        let entry = visible.remove(at: source)
        visible.insert(entry, at: min(destination, visible.count))
        entries = order == .firstInFirstOut ? visible : visible.reversed()
        generation &+= 1
        undoRemoval = nil
        undoClear = nil
    }

    @discardableResult
    func remove(entryID: UUID) -> Bool {
        remove(entryID: entryID, recordUndo: true)
    }

    func clear() {
        guard !entries.isEmpty, activeUse == nil else { return }
        undoClear = entries
        entries.removeAll()
        undoRemoval = nil
        generation &+= 1
        finishEmptyQueue()
    }

    func stopAndClear() {
        onStop?()
        entries.removeAll()
        activeUse = nil
        undoRemoval = nil
        undoClear = nil
        isCollecting = false
        generation &+= 1
        requestGeneration &+= 1
        collectionGeneration &+= 1
        phase = .inactive
    }

    @discardableResult
    func beginUse(entryID: UUID, action: PasteQueueAction, target: PasteTarget?) -> PasteQueueUse? {
        guard isWindowVisible(), case .active = phase,
              let entry = entries.first(where: { $0.id == entryID }) else { return nil }
        let use = PasteQueueUse(id: UUID(), entryID: entry.id, storeIdentity: storeIdentity, ref: entry.ref,
                                action: action, target: target, queueGeneration: generation)
        activeUse = use
        phase = .using(entryID: entry.id, useID: use.id)
        return use
    }

    func beginNextUse(action: PasteQueueAction, target: PasteTarget?) -> PasteQueueUse? {
        guard let nextEntry else { return nil }
        return beginUse(entryID: nextEntry.id, action: action, target: target)
    }

    func accepts(useID: UUID) -> Bool { activeUse?.id == useID }

    func finish(useID: UUID, outcome: PasteOutcome) {
        guard let use = activeUse, use.id == useID else { return }
        switch outcome {
        case .copied, .dispatched:
            activeUse = nil
            _ = remove(entryID: use.entryID, recordUndo: true)
            if !entries.isEmpty { phase = .active }
        case .copiedInstead(let fallback):
            activeUse = nil
            phase = .paused(.copiedInstead(fallback), entryID: use.entryID)
        case .needsConfirmation:
            phase = .awaitingConfirmation(entryID: use.entryID, useID: use.id)
        case .refused(let refusal):
            activeUse = nil
            phase = .paused(.refused(refusal), entryID: use.entryID)
        }
    }

    func cancel(useID: UUID) {
        guard activeUse?.id == useID else { return }
        activeUse = nil
        phase = entries.isEmpty ? .inactive : .active
    }

    func resume() {
        guard case .paused = phase else {
            if case .inactive = phase, !entries.isEmpty { phase = .active }
            return
        }
        phase = entries.isEmpty ? .inactive : .active
    }

    func confirmManuallyPasted(entryID: UUID) {
        guard case .paused(.copiedInstead, let pausedID) = phase, pausedID == entryID else { return }
        _ = remove(entryID: entryID, recordUndo: true)
        if !entries.isEmpty { phase = .active }
    }

    func undoLastRemoval() {
        guard isWindowVisible() else { return }
        if let cleared = undoClear, entries.isEmpty, activeUse == nil {
            entries = cleared
            undoClear = nil
            generation &+= 1
            // Restoring data must not silently restore the ordinary Command-V interception.
            phase = .inactive
            return
        }
        guard let removal = undoRemoval, entries.allSatisfy({ $0.id != removal.entry.id }), activeUse == nil else { return }
        if let before = removal.beforeID, let index = entries.firstIndex(where: { $0.id == before }) {
            entries.insert(removal.entry, at: index + 1)
        } else if let after = removal.afterID, let index = entries.firstIndex(where: { $0.id == after }) {
            entries.insert(removal.entry, at: index)
        } else {
            entries.append(removal.entry)
        }
        undoRemoval = nil
        generation &+= 1
        phase = .active
    }

    private func remove(entryID: UUID, recordUndo: Bool) -> Bool {
        guard activeUse?.entryID != entryID else { return false }
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return false }
        let removal = Removal(entry: entries[index],
                              beforeID: index > entries.startIndex ? entries[index - 1].id : nil,
                              afterID: index + 1 < entries.endIndex ? entries[index + 1].id : nil)
        entries.remove(at: index)
        undoRemoval = recordUndo ? removal : nil
        undoClear = nil
        generation &+= 1
        if activeUse == nil {
            if entries.isEmpty {
                finishEmptyQueue()
            } else if case .paused(_, let pausedID) = phase, pausedID == entryID {
                phase = .active
            }
        }
        return true
    }

    /// Ending the last queued item ends collection as well. An empty queue that was explicitly put into collection
    /// mode is left alone until its first asynchronous capture arrives.
    private func finishEmptyQueue() {
        if isCollecting {
            isCollecting = false
            collectionGeneration &+= 1
        }
        requestGeneration &+= 1
        phase = .inactive
    }
}

/// Runs every non-template queue action through the same paste service as Quick Access. The queue owns entry state;
/// this coordinator owns only the one request or terminal review currently associated with that state.
@MainActor
final class PasteQueueCoordinator {
    typealias TemplateHandler = @MainActor (PasteQueueEntry, PasteQueueUse,
                                             @escaping @MainActor () -> Void) -> Void

    private struct PendingReview {
        let use: PasteQueueUse
        let session: PasteSession
        let generation: UInt64
        let review: CommandReview
        let dismiss: @MainActor () -> Void
    }

    let queue: PasteQueueSession
    private let paste: PasteService
    private let validate: @Sendable (PasteQueueEntry) async -> Bool
    /// Nil means the physical Return state cannot be trusted, so a Terminal action only copies and keeps its item.
    private let returnIsDown: @MainActor () -> Bool?
    private var pendingReview: PendingReview?
    private var activeSession: PasteSession?
    private var activeUseID: UUID?
    var useTemplate: TemplateHandler?
    var onStopActiveUse: (@MainActor (UUID) -> Void)?
    var onCommandReview: (@MainActor (UUID, CommandReview) -> Void)?
    var onOutcome: (@MainActor (UUID, PasteOutcome) -> Void)?

    init(queue: PasteQueueSession, paste: PasteService,
         returnIsDown: @escaping @MainActor () -> Bool? = { nil },
         validate: @escaping @Sendable (PasteQueueEntry) async -> Bool = { _ in true }) {
        self.queue = queue
        self.paste = paste
        self.returnIsDown = returnIsDown
        self.validate = validate
        queue.onStop = { [weak self] in
            guard let self else { return }
            if let activeUseID { onStopActiveUse?(activeUseID) }
            endActiveSession()
        }
    }

    func takeNext(target: PasteTarget?, dismiss: @escaping @MainActor () -> Void = {}) async {
        guard let entry = queue.nextEntry else { return }
        await take(entryID: entry.id, action: .paste, target: target, dismiss: dismiss)
    }

    func recordCurrentTarget() -> PasteTarget? {
        paste.currentExternalTarget()
    }

    func takeFromCurrentTarget(entryID: UUID, dismiss: @escaping @MainActor () -> Void = {}) async {
        await take(entryID: entryID, action: .paste, target: recordCurrentTarget(), dismiss: dismiss)
    }

    func take(entryID: UUID, action: PasteQueueAction, target: PasteTarget?,
              dismiss: @escaping @MainActor () -> Void = {}) async {
        let target = target?.isFinder == true
            || target?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : target
        guard let entry = queue.entries.first(where: { $0.id == entryID }),
              let use = queue.beginUse(entryID: entryID, action: action, target: target) else { return }
        let isValid = await validate(entry)
        guard queue.accepts(useID: use.id) else { return }
        guard queue.isWindowVisible() else {
            queue.cancel(useID: use.id)
            return
        }
        guard isValid else {
            queue.finish(useID: use.id, outcome: .refused(.stale))
            onOutcome?(use.id, .refused(.stale))
            return
        }
        if entry.expectedMemoKind == .promptTemplate {
            guard let useTemplate else {
                queue.finish(useID: use.id, outcome: .refused(.contentUnavailable))
                onOutcome?(use.id, .refused(.contentUnavailable))
                return
            }
            useTemplate(entry, use, dismiss)
            return
        }
        let session = paste.beginSession(target: target, queueWindowIsVisible: queue.isWindowVisible)
        activeSession = session
        activeUseID = use.id
        let generation = session.advanceQueryGeneration()
        let delivery: PasteDelivery = action == .paste ? .paste : .copy
        var request = PasteRequest(ref: entry.ref, queryGeneration: generation, mode: .original,
                                   session: session, delivery: delivery, dismiss: dismiss)
        guardTerminalReturn(for: use, request: &request)
        await execute(request, use: use, dismiss: dismiss)
    }

    func finishTemplate(useID: UUID, outcome: PasteOutcome) {
        guard queue.accepts(useID: useID) else { return }
        queue.finish(useID: useID, outcome: outcome)
        endActiveSession()
        onOutcome?(useID, outcome)
    }

    func cancelTemplate(useID: UUID) {
        guard queue.accepts(useID: useID) else { return }
        queue.cancel(useID: useID)
        endActiveSession()
    }

    func beginTemplateSession(useID: UUID, target: PasteTarget?) -> PasteSession? {
        guard queue.isWindowVisible(), queue.accepts(useID: useID) else { return nil }
        let session = paste.beginSession(target: target?.isFinder == true ? nil : target,
                                        queueWindowIsVisible: queue.isWindowVisible)
        activeSession = session
        activeUseID = useID
        return session
    }

    func returnIsDownForTerminalPaste() -> Bool? { returnIsDown() }

    func confirmCommand(useID: UUID) async {
        guard let pending = pendingReview, pending.use.id == useID else { return }
        var request = PasteRequest(ref: pending.use.ref, queryGeneration: pending.generation, mode: .original,
                                   session: pending.session,
                                   delivery: pending.use.action == .paste ? .paste : .copy,
                                   dismiss: pending.dismiss)
        request.confirmation = pending.review.confirmation
        guardTerminalReturn(for: pending.use, request: &request)
        pendingReview = nil
        await execute(request, use: pending.use, dismiss: pending.dismiss)
    }

    func cancelCommand(useID: UUID) {
        guard pendingReview?.use.id == useID else { return }
        endActiveSession()
        queue.cancel(useID: useID)
    }

    private func execute(_ request: PasteRequest, use: PasteQueueUse,
                         dismiss: @escaping @MainActor () -> Void) async {
        let outcome = await paste.execute(request)
        guard queue.accepts(useID: use.id), activeUseID == use.id else { return }
        queue.finish(useID: use.id, outcome: outcome)
        if case .needsConfirmation(let review) = outcome {
            pendingReview = PendingReview(use: use, session: request.session,
                                          generation: request.queryGeneration, review: review, dismiss: dismiss)
            onCommandReview?(use.id, review)
        } else {
            pendingReview = nil
            endActiveSession()
        }
        onOutcome?(use.id, outcome)
    }

    private func guardTerminalReturn(for use: PasteQueueUse, request: inout PasteRequest) {
        guard use.action == .paste, use.target?.isTerminal == true else { return }
        request.returnIsDown = { [returnIsDown] in returnIsDown() ?? true }
    }

    private func endActiveSession() {
        activeSession?.end()
        activeSession = nil
        activeUseID = nil
        pendingReview = nil
    }
}
