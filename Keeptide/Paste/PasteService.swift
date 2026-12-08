import AppKit
import Foundation

enum PasteMode: Equatable, Sendable {
    case original, plainText
    /// The menu's Copy As-Is: the clip as captured, never a command and never a paste.
    case asIs
}

/// What a request writes.
enum PasteFormat: Equatable, Sendable {
    case original, plainText
    /// The clip's plain text without one trailing line break, reviewed first when it needs it: `TerminalCommand`.
    case command
    /// Only the clip's images and file references (`PasteboardWriter.prepareWithoutText`): never its text, its links
    /// or any other data, nor an image that is text as well, such as SVG. A file reference whose path breaks the line
    /// or holds a control or invisible character refuses the clip.
    case originalWithoutText

    /// For a terminal, text reaches the clipboard only as a command, so no request can paste it another way:
    /// - text and links are a command in either mode;
    /// - any other clip is a command as plain text, and otherwise keeps only its images and file references.
    ///
    /// Copy As-Is keeps the clip as captured, and every other target gets the format asked for.
    static func resolve(mode: PasteMode, target: PasteTarget?, kind: ContentKind) -> PasteFormat {
        guard mode != .asIs, target?.isTerminal == true else { return mode == .plainText ? .plainText : .original }
        if kind == .text || kind == .url || mode == .plainText { return .command }
        return .originalWithoutText
    }
}

enum PasteRefusal: Error, Equatable, Sendable {
    /// A newer query, selection or session owns the action now.
    case stale
    /// The content changed, was removed, or cannot be written in its original formats.
    case contentUnavailable
    case noPlainText
    case writeFailed
    /// A command longer than the confirmation card shows whole. Copy As-Is still copies it.
    case commandTooLong
    /// A terminal's session has nothing of the clip to take: no text to make a command of, and no image or file
    /// reference. Copy As-Is still copies it.
    case terminalCannotTake
}

enum PasteDelivery: Equatable, Sendable {
    case copy, paste
}

/// Why a paste that was asked for became a copy.
enum DirectPasteFallback: Equatable, Sendable {
    case noTarget, testSessionTarget, notPermitted, targetChanged, secureInput, cannotSendKeystroke
    /// Return or keypad Enter was down as the panel was about to hide: hidden, it would have left the key's repeats
    /// to the target.
    case returnHeld
}

enum DirectPasteAvailability: Equatable, Sendable {
    case paste(PasteTarget)
    case copy(DirectPasteFallback)
}

enum PasteOutcome: Equatable, Sendable {
    case copied
    /// ⌘V was posted to the checked target. It does not prove the target pasted.
    case dispatched(PasteTarget)
    /// A paste was asked for and a check failed, so the clip was only copied.
    case copiedInstead(DirectPasteFallback)
    /// The command needs a review first. Nothing was written or sent; confirming sends the request again with the
    /// review's confirmation.
    case needsConfirmation(CommandReview)
    case refused(PasteRefusal)
}

/// One panel or library session. A request carries the query generation it was
/// made for; advancing the generation or ending the session refuses it.
@MainActor
final class PasteSession {
    /// Shared by every session, so a number from one session never matches another's.
    private static var lastGeneration: UInt64 = 0
    /// The app window recorded for this session, by `beginSession()` or carried over by `beginSession(target:)`;
    /// nil means copy only.
    let target: PasteTarget?
    let sessionGeneration: UInt64
    private(set) var queryGeneration: UInt64 = 0
    private(set) var isOpen = true
    fileprivate let queueWindowIsVisible: (@MainActor () -> Bool)?
    /// The one command confirmation this session accepts. Each review replaces it, and the write it lets through
    /// uses it up.
    fileprivate var pendingConfirmation: CommandConfirmation?

    fileprivate init(target: PasteTarget?, queueWindowIsVisible: (@MainActor () -> Bool)?) {
        self.target = target
        self.queueWindowIsVisible = queueWindowIsVisible
        Self.lastGeneration += 1
        sessionGeneration = Self.lastGeneration
    }

    @discardableResult
    func advanceQueryGeneration() -> UInt64 {
        Self.lastGeneration += 1
        queryGeneration = Self.lastGeneration
        return queryGeneration
    }

    func end() {
        isOpen = false
    }

    func accepts(_ generation: UInt64) -> Bool {
        isOpen && generation == queryGeneration && (queueWindowIsVisible?() ?? true)
    }
}

@MainActor
struct PasteRequest {
    let ref: ContentRef
    let queryGeneration: UInt64
    let mode: PasteMode
    let session: PasteSession
    var delivery: PasteDelivery = .copy
    /// Called after the clipboard write and before the last target check. Quick Access dismisses its key panel
    /// here. The nonactivating queue stays visible while the keystroke goes directly to the target process.
    var dismiss: (@MainActor () -> Void)? = nil
    /// Whether Return or keypad Enter is down in the panel now. A paste asks once, after the clipboard is written and
    /// just before `dismiss`, and with one down it copies instead: nothing is hidden or sent.
    var returnIsDown: (@MainActor () -> Bool)? = nil
    /// The confirmation from the review of this command, once the user confirms it.
    var confirmation: CommandConfirmation? = nil
    /// A result saved beside the item, written in the item's place, as the result column asks.
    var derivedText: DerivedTextPaste? = nil
    /// A validated, one-use expansion of a prompt template.
    var template: TemplatePaste? = nil
}

/// Which saved result a request writes for its item. The service reads it again as the action runs and writes it only
/// while it is still that whole result: one replaced, cut short or gone meanwhile is refused.
struct DerivedTextPaste: Equatable, Sendable {
    let id: UUID
    let operation: DerivedTextOperation
    let textDigest: Data
}

/// A form owns its authorization, including the single review it may have in flight.
final class TemplateUseAuthorization: Sendable, Equatable {
    let id = UUID()
    @MainActor private var used = false
    @MainActor private var review: CommandConfirmation?

    static func == (lhs: TemplateUseAuthorization, rhs: TemplateUseAuthorization) -> Bool { lhs === rhs }

    @MainActor func claim(_ presented: CommandConfirmation?) -> Bool {
        if used {
            guard let presented, review == presented else { return false }
            review = nil
        } else {
            guard presented == nil else { return false }
            used = true
        }
        return true
    }

    @MainActor func awaitConfirmation(_ next: CommandConfirmation) { review = next }
}

struct TemplatePaste: Equatable, Sendable {
    let authorization: TemplateUseAuthorization
    var useID: UUID { authorization.id }
    let source: ContentRef
    let memoFingerprint: Data
    let values: [String: String]
    let text: String
    let textDigest: Data
}

/// The one path from a selected row to the clipboard. It re-reads the content,
/// re-checks the request after every suspension, and records one use receipt
/// per successful action. A paste also needs every target check to pass, both
/// before the clipboard write and immediately before sending the keystroke, and Return
/// must be up. When those checks fail, the clip is only copied. Text for a terminal is a
/// command, and a command that needs a review is written only once the user
/// confirms it.
@MainActor
final class PasteService {
    /// The longest command, in UTF-8 bytes once its trailing line break is removed. Every command is held to it,
    /// whether or not it needs a review, and a longer one is refused before it is reviewed or encoded: the
    /// confirmation card shows a command's whole text, so a command is never reviewed in part. Copy As-Is is not a
    /// command and has no limit.
    private static let maximumCommandByteCount = 262_144

    private let pasteboard: NSPasteboard
    private let read: @Sendable (ContentRef) async throws -> ResolvedContent
    private let recordUse: @Sendable (UseReceipt) async throws -> Void
    private let didWrite: @MainActor (OwnWriteToken) -> Void
    /// The saved result of an operation for an item's content, while that content is current.
    private let readDerivedText: @Sendable (ContentRef, DerivedTextOperation) async throws -> DerivedText?
    /// Re-reads the source memo and accepts this expansion only while its template identity and fingerprint match.
    private let validateTemplate: @Sendable (TemplatePaste) async throws -> Bool
    /// A use ID is reserved before the first suspension. Only its own terminal confirmation may consume it again.
    private let system: DirectPasteSystem
    /// The one bundle identifier a test session may paste into: other apps read the general clipboard, not
    /// the session's.
    private let directPasteOnlyTo: String?
    /// Only the newest session may paste.
    private var latestSessionGeneration: UInt64 = 0
    /// Called on a caller's programming error. Debug builds stop here; tests replace it to watch for a call.
    var reportProgrammingError: @MainActor (String) -> Void = { assertionFailure($0) }

    init(pasteboard: NSPasteboard,
         read: @escaping @Sendable (ContentRef) async throws -> ResolvedContent,
         recordUse: @escaping @Sendable (UseReceipt) async throws -> Void,
         didWrite: @escaping @MainActor (OwnWriteToken) -> Void,
         system: DirectPasteSystem = .unavailable,
         directPasteOnlyTo: String? = nil,
         readDerivedText: @escaping @Sendable (ContentRef, DerivedTextOperation) async throws -> DerivedText? = {
             _, _ in nil
         },
         validateTemplate: @escaping @Sendable (TemplatePaste) async throws -> Bool = { _ in false }) {
        self.pasteboard = pasteboard
        self.read = read
        self.recordUse = recordUse
        self.didWrite = didWrite
        self.readDerivedText = readDerivedText
        self.validateTemplate = validateTemplate
        self.system = system
        self.directPasteOnlyTo = directPasteOnlyTo
    }

    /// A session whose target is the app window in front now, if any. Finder is never the target, so with it in front
    /// the session only copies: the window check cannot tell its desktop from one of its windows, and a paste into
    /// Finder copies files.
    func beginSession() -> PasteSession { beginSession(target: currentExternalTarget()) }

    func currentExternalTarget() -> PasteTarget? {
        let front = system.frontmostTarget()
        return front?.isFinder == true ? nil : front
    }

    /// While Keeptide owns Command-V, send to the revalidated process so the posted event cannot reenter the binding.
    var isQueueShortcutRegistered: @MainActor () -> Bool = { false }
    func queueShortcutFallback(for target: PasteTarget?) -> DirectPasteFallback? {
        guard system.canPostEvents() else { return .notPermitted }
        guard let target else { return .noTarget }
        if let directPasteOnlyTo, directPasteOnlyTo != target.bundleIdentifier { return .testSessionTarget }
        return system.isSecureInputEnabled() ? .secureInput : nil
    }

    /// A session with a target recorded earlier, or none. The system is not asked.
    func beginSession(target: PasteTarget?, queueWindowIsVisible: (@MainActor () -> Bool)? = nil) -> PasteSession {
        let session = PasteSession(target: target, queueWindowIsVisible: queueWindowIsVisible)
        latestSessionGeneration = session.sessionGeneration
        return session
    }

    /// Whether a paste in this session could be sent now: the first failing check, in order, or the target.
    /// It only asks the system and changes nothing.
    func availability(for session: PasteSession) -> DirectPasteAvailability {
        guard let target = session.target else { return .copy(.noTarget) }
        if let directPasteOnlyTo, target.bundleIdentifier != directPasteOnlyTo { return .copy(.testSessionTarget) }
        guard system.canPostEvents() else { return .copy(.notPermitted) }
        guard session.isOpen, session.sessionGeneration == latestSessionGeneration,
              system.frontmostTarget() == target else { return .copy(.targetChanged) }
        guard !system.isSecureInputEnabled() else { return .copy(.secureInput) }
        guard system.commandVKeyCode() != nil else { return .copy(.cannotSendKeystroke) }
        return .paste(target)
    }

    /// How System Settings lets Keeptide paste on this Mac, for what Keeptide says about it.
    var setup: DirectPasteSetup { system.setup }

    /// Asks the system for access, and opens its settings pane when it is not granted. The request API's answer is not
    /// a permission read; only a later `canPostEvents` preflight may turn direct paste on.
    func requestDirectPasteAccess() {
        if !system.requestPostEventAccess() { system.openAccessibilitySettings() }
    }

    /// Whether Keeptide can paste directly, for Settings and the panel to say. It only asks the system.
    func accessState() -> DirectPasteAccessState {
        system.canPostEvents() ? .on : .off
    }

    /// Copies text the panel shows, such as text recognized in an image or part of it, as plain text marked as
    /// Keeptide's own, so capture skips it. No item's use is counted, and no session or target is involved: the panel
    /// stays as it is. Returns whether the clipboard was written.
    @discardableResult
    func copyText(_ text: String) -> Bool {
        guard let prepared = try? PasteboardWriter.preparePlainText(text),
              let token = try? PasteboardWriter(pasteboard: pasteboard).write(prepared) else { return false }
        didWrite(token)
        return true
    }

    func execute(_ request: PasteRequest) async -> PasteOutcome {
        let session = request.session
        let generation = request.queryGeneration
        guard session.accepts(generation) else { return .refused(.stale) }
        if let template = request.template { return await execute(template, for: request) }
        if let derivedText = request.derivedText { return await execute(derivedText, for: request) }

        let content: ResolvedContent
        do {
            content = try await read(request.ref)
        } catch {
            return .refused(session.accepts(generation) ? .contentUnavailable : .stale)
        }
        guard session.accepts(generation) else { return .refused(.stale) }

        let mode = request.mode
        let target = session.target
        let maximumCommandByteCount = Self.maximumCommandByteCount
        let prepared: (content: PreparedPasteboardContent, command: TerminalCommand?)
        do {
            prepared = try await Task.detached(priority: .userInitiated) {
                // The kind comes from the content read, never from the row the panel shows.
                let representations = content.representations
                let hasLocalReference = representations.contains { $0.storage == .localReference }
                let kind = ContentKind.classify(typeIdentifiers: representations.map(\.typeIdentifier),
                                                hasLocalReference: hasLocalReference)
                switch PasteFormat.resolve(mode: mode, target: target, kind: kind) {
                case .original: return (try PasteboardWriter.prepare(content), nil)
                case .originalWithoutText: return (try PasteboardWriter.prepareWithoutText(content), nil)
                case .plainText: return (try PasteboardWriter.preparePlainText(content), nil)
                case .command:
                    return try PasteboardWriter.prepareCommand(content, maximumByteCount: maximumCommandByteCount)
                }
            }.value
        } catch {
            guard session.accepts(generation) else { return .refused(.stale) }
            switch error as? PasteboardWriterError {
            case .noPlainText?: return .refused(.noPlainText)
            case .noImageOrFileReference?, .unsafeFileReference?: return .refused(.terminalCannotTake)
            case .commandTooLong?: return .refused(.commandTooLong)
            default: return .refused(.contentUnavailable)
            }
        }
        guard session.accepts(generation) else { return .refused(.stale) }
        return deliver(prepared.content, command: prepared.command, of: .content(content.ref), for: request)
    }

    /// A saved result written in its item's place. It is read again first, and written only while it is the whole
    /// result that was asked for and its item is unchanged: a result is plain text, so it is that text for any app and
    /// a command for a terminal, reviewed like any other. Taking a result counts no use of its item.
    private func execute(_ wanted: DerivedTextPaste, for request: PasteRequest) async -> PasteOutcome {
        let session = request.session
        let generation = request.queryGeneration
        let result: DerivedText?
        do {
            result = try await readDerivedText(request.ref, wanted.operation)
        } catch {
            return .refused(session.accepts(generation) ? .contentUnavailable : .stale)
        }
        guard session.accepts(generation) else { return .refused(.stale) }
        guard let result, result.id == wanted.id, result.textDigest == wanted.textDigest,
              result.status == .complete else { return .refused(.contentUnavailable) }
        let format = PasteFormat.resolve(mode: request.mode, target: session.target, kind: .text)
        let text = result.text
        let maximumCommandByteCount = Self.maximumCommandByteCount
        let prepared: (content: PreparedPasteboardContent, command: TerminalCommand?)
        do {
            prepared = try await Task.detached(priority: .userInitiated) {
                if format == .command {
                    return try PasteboardWriter.prepareCommand(text: text, maximumByteCount: maximumCommandByteCount)
                }
                return (try PasteboardWriter.preparePlainText(text), nil)
            }.value
        } catch {
            guard session.accepts(generation) else { return .refused(.stale) }
            switch error as? PasteboardWriterError {
            case .noPlainText?: return .refused(.noPlainText)
            case .commandTooLong?: return .refused(.commandTooLong)
            default: return .refused(.contentUnavailable)
            }
        }
        guard session.accepts(generation) else { return .refused(.stale) }
        return deliver(prepared.content, command: prepared.command,
                       of: .derivedText(id: result.id, source: result.source, textDigest: result.textDigest),
                       for: request)
    }

    private func execute(_ wanted: TemplatePaste, for request: PasteRequest) async -> PasteOutcome {
        let session = request.session
        let generation = request.queryGeneration
        guard wanted.source == request.ref,
              wanted.textDigest == ContentDigest.sha256(Data(wanted.text.utf8)) else {
            return .refused(.stale)
        }
        guard wanted.authorization.claim(request.confirmation) else { return .refused(.stale) }
        do {
            guard try await validateTemplate(wanted) else { return .refused(.stale) }
        } catch StoreError.staleReference, StoreError.preconditionFailed, is PromptTemplateDiagnostics {
            return .refused(.stale)
        } catch {
            return .refused(session.accepts(generation) ? .contentUnavailable : .stale)
        }
        guard session.accepts(generation) else { return .refused(.stale) }
        let format = PasteFormat.resolve(mode: request.mode, target: session.target, kind: .text)
        let maximumCommandByteCount = Self.maximumCommandByteCount
        let prepared: (content: PreparedPasteboardContent, command: TerminalCommand?)
        do {
            prepared = try await Task.detached(priority: .userInitiated) {
                if format == .command {
                    return try PasteboardWriter.prepareCommand(
                        text: wanted.text, maximumByteCount: maximumCommandByteCount
                    )
                }
                return (try PasteboardWriter.preparePlainText(wanted.text), nil)
            }.value
        } catch {
            guard session.accepts(generation) else { return .refused(.stale) }
            switch error as? PasteboardWriterError {
            case .noPlainText?: return .refused(.noPlainText)
            case .commandTooLong?: return .refused(.commandTooLong)
            default: return .refused(.contentUnavailable)
            }
        }
        guard session.accepts(generation) else { return .refused(.stale) }
        let outcome = deliver(
            prepared.content, command: prepared.command,
            of: .template(
                useID: wanted.useID, source: wanted.source,
                memoFingerprint: wanted.memoFingerprint, textDigest: wanted.textDigest
            ),
            for: request
        )
        if case .needsConfirmation(let review) = outcome {
            wanted.authorization.awaitConfirmation(review.confirmation)
        }
        return outcome
    }

    /// Writes the clip and posts one ⌘V when the target checks pass again after the presentation callback.
    /// With Return or keypad Enter down, the clip is only copied. A
    /// command that needs a review is written only with the session's pending confirmation for exactly this content,
    /// mode and delivery. `subject` is what was read: the confirmation names it, and so does the use receipt of an
    /// item's own content; a result counts no use. It is
    /// synchronous so that the compiler rejects any suspension here: nothing else on the main actor runs between the
    /// checks, the confirmation, the write, hiding the panel and the keystroke, so no key event either.
    private func deliver(_ prepared: PreparedPasteboardContent, command: TerminalCommand?, of subject: PasteSubject,
                         for request: PasteRequest) -> PasteOutcome {
        let session = request.session
        let check: DirectPasteAvailability?
        // Copy As-Is only ever copies, whatever delivery was asked for.
        switch request.mode == .asIs ? .copy : request.delivery {
        case .copy:
            check = nil
        case .paste where request.dismiss == nil:
            // Never post while the panel may still be key: the keystroke could reach Keeptide's own panel.
            reportProgrammingError("A paste request must provide its presentation callback before ⌘V is posted.")
            check = .copy(.cannotSendKeystroke)
        case .paste:
            check = availability(for: session)
        }
        if let command, command.needsConfirmation {
            // The delivery is part of what was confirmed, so a command confirmed for a copy is never pasted.
            let delivery: PasteDelivery = if case .paste? = check { .paste } else { .copy }
            if let presented = request.confirmation, presented == session.pendingConfirmation,
               presented.sessionGeneration == session.sessionGeneration, presented.subject == subject,
               presented.mode == request.mode, presented.delivery == delivery {
                session.pendingConfirmation = nil
            } else {
                // Nothing is written, hidden, sent or counted until the user confirms this review.
                let confirmation = CommandConfirmation(id: UUID(), sessionGeneration: session.sessionGeneration,
                                                       subject: subject, mode: request.mode, delivery: delivery)
                session.pendingConfirmation = confirmation
                return .needsConfirmation(CommandReview(confirmation: confirmation, command: command,
                                                        targetName: session.target?.name,
                                                        isRenewal: request.confirmation != nil))
            }
        }
        let token: OwnWriteToken
        do {
            token = try PasteboardWriter(pasteboard: pasteboard).write(prepared)
        } catch {
            return .refused(.writeFailed)
        }
        didWrite(token)
        // The copy is done once the clipboard is written, whatever happens to the paste: one receipt per
        // action, stored without holding up the caller. One that cannot be stored never undoes the copy.
        let usedRef: ContentRef? = switch subject {
        case .content(let ref): ref
        case .template(_, let source, _, _): source
        case .derivedText: nil
        }
        if let ref = usedRef {
            let recordUse = recordUse
            let receipt = UseReceipt(ref: ref, outcome: .success)
            Task { try? await recordUse(receipt) }
        }
        switch check {
        case nil: return .copied
        case .copy(let fallback)?: return .copiedInstead(fallback)
        case .paste?: break
        }
        // Hidden with Return or keypad Enter down, the panel would leave the key's repeats to the target, where a
        // terminal would run what it holds. The panel stays, and closes once the key is up.
        if request.returnIsDown?() == true { return .copiedInstead(.returnHeld) }
        request.dismiss?()
        // Hiding the panel can bring another window forward, so every check runs again.
        switch availability(for: session) {
        case .copy(let fallback):
            return .copiedInstead(fallback)
        case .paste(let target):
            // Resolved again here, after `dismiss`: the keyboard layout can change while the panel hides.
            guard let keyCode = system.commandVKeyCode() else { return .copiedInstead(.cannotSendKeystroke) }
            // A visible queue owns the global paste shortcut. Deliver directly to the revalidated target process.
            let sent = (session.queueWindowIsVisible != nil || isQueueShortcutRegistered())
                ? system.postQueueCommandV(keyCode, target.processIdentifier)
                : system.postCommandV(keyCode)
            guard sent else {
                return .copiedInstead(.cannotSendKeystroke)
            }
            return .dispatched(target)
        }
    }
}
