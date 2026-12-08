import AppKit
import Carbon.HIToolbox

/// What Escape may peel in the panel besides the search field's own text.
struct QuickAccessEscapeContext {
    /// A command waits on the review card, which lies in the preview's place.
    var hasCommandReview = false
    /// A result column asks before a request goes to a cloud model.
    var hasQuestion = false
    /// A column of text shows beside the preview.
    var hasResultColumn = false
    var isPreviewExpanded = false
    var hasFilters = false
    /// A list other than All is listed.
    var hasList = false
    var isSearchExpanded = false
}

/// The panel's search field. It draws only its text: the toolbar's search control draws the round icon or the pill
/// around it, the magnifier and the clear button.
final class QuickAccessSearchField: NSSearchField, NSSearchFieldDelegate {
    /// The committed query; never reported while an input method has marked text.
    var onQueryChange: ((String) -> Void)?
    /// Text went into the field, an input method's first key included, so the search should show it.
    var onType: (() -> Void)?
    /// Commands from keys the field does not handle natively.
    var onCommand: ((QuickAccessCommand) -> Void)?
    /// Escape layers handled outside the field: cancelling a command review, collapsing the preview, clearing filters,
    /// folding the search.
    var onEscape: ((QuickAccessEscapeAction) -> Void)?
    var escapeContext: () -> QuickAccessEscapeContext = { QuickAccessEscapeContext() }

    init() {
        super.init(frame: .zero)
        isBezeled = false
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = .systemFont(ofSize: 13)
        textColor = ToolbarPalette.fieldText
        setPrompt("Search")
        // The field's own magnifier and cancel button stay, for what they do, and are neither drawn nor read: the
        // search control has its own.
        if let cell = cell as? NSSearchFieldCell {
            for button in [cell.searchButtonCell, cell.cancelButtonCell].compactMap({ $0 }) {
                button.isTransparent = true
                button.setAccessibilityElement(false)
            }
        }
        delegate = self
        setAccessibilityLabel("Quick access query")
        setAccessibilityIdentifier("Quick access query")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The placeholder: what the search searches.
    func setPrompt(_ prompt: String) {
        guard placeholderAttributedString?.string != prompt else { return }
        placeholderAttributedString = NSAttributedString(string: prompt, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: ToolbarPalette.placeholder,
        ])
    }

    // The text takes the whole field; the search control draws the magnifier and the clear button.

    override func rectForSearchText(whenCentered isCentered: Bool) -> NSRect { bounds }

    override func rectForSearchButton(whenCentered isCentered: Bool) -> NSRect { .zero }

    override func rectForCancelButton(whenCentered isCentered: Bool) -> NSRect { .zero }

    /// Folded, the field lies undrawn under the search's icon, which takes the pointer with the arrow.
    override func resetCursorRects() {
        guard alphaValue > 0 else { return }
        super.resetCursorRects()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let editor = currentEditor() as? NSTextView else { return }
        if !editor.string.isEmpty { onType?() }
        guard !editor.hasMarkedText() else { return }
        onQueryChange?(stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let key: QuickAccessKey
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            return escape(textView)
        case #selector(NSResponder.insertNewline(_:)):
            key = .returnKey
        case #selector(NSResponder.moveDown(_:)):
            key = .down
        case #selector(NSResponder.moveLeft(_:)):
            key = .left
        case #selector(NSResponder.moveRight(_:)):
            key = .right
        case #selector(NSResponder.insertTab(_:)):
            key = .tab
        case #selector(NSResponder.insertBacktab(_:)):
            key = .backTab
        default:
            return false
        }
        return route(key, in: textView)
    }

    /// Space types text, so it never arrives here as a command; the field editor asks before typing it. An
    /// empty field has no use for it and opens the preview; in a query or a composition it is a space. Held
    /// in an empty field, it acts once: its repeats are taken and dropped, not typed.
    func handleSpace(in editor: QuickAccessFieldEditor, isRepeat: Bool) -> Bool {
        route(.space, in: editor, acts: !isRepeat)
    }

    /// Keys with native meaning in the field, such as the arrows in a query, and keys that belong to a
    /// composition pass through. A key that does not `act` is still taken when it has a command here.
    private func route(_ key: QuickAccessKey, in editor: NSTextView, acts: Bool = true) -> Bool {
        let command = QuickAccessKeyRouter.command(for: QuickAccessKeyInput(
            key: key, shift: NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false, focus: .searchField,
            eventBeganWithMarkedText: (editor as? QuickAccessFieldEditor)?.currentEventBeganWithMarkedText ?? false,
            queryIsEmpty: editor.string.isEmpty
        ))
        guard command != .passThrough else { return false }
        if acts { onCommand?(command) }
        return true
    }

    private func escape(_ textView: NSTextView) -> Bool {
        let context = escapeContext()
        let action = QuickAccessEscapePolicy.action(hasMarkedText: textView.hasMarkedText(),
                                                    hasCommandReview: context.hasCommandReview,
                                                    hasQuestion: context.hasQuestion,
                                                    hasResultColumn: context.hasResultColumn,
                                                    isPreviewExpanded: context.isPreviewExpanded,
                                                    hasQuery: !stringValue.isEmpty, hasFilters: context.hasFilters,
                                                    hasList: context.hasList,
                                                    isSearchExpanded: context.isSearchExpanded)
        switch action {
        case .cancelComposition:
            // The input method already declined Escape. Remove only its marked range;
            // discardMarkedText alone does not clear the editor's marked range.
            textView.insertText("", replacementRange: textView.markedRange())
            textView.inputContext?.discardMarkedText()
            return true
        case .cancelCommandReview, .cancelQuestion, .closeResultColumn, .collapsePreview, .foldSearch:
            onEscape?(action)
            return true
        case .clearQuery:
            onEscape?(action)
            // Use native clearing so Undo and change notifications are preserved.
            return stringValue.isEmpty
        case .closePanel:
            window?.performClose(nil)
            return true
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeKey),
                                              name: NSWindow.didBecomeKeyNotification, object: window)
        focusIfNeeded()
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) { focusIfNeeded() }

    private func focusIfNeeded() {
        guard let window, window.isKeyWindow, currentEditor() == nil else { return }
        // Keep focus another control in the panel already holds, such as the strip.
        guard window.firstResponder == nil || window.firstResponder === window else { return }
        window.makeFirstResponder(self)
    }
}

/// The search field's editor. It records whether each key event began inside an input
/// method composition, so the key that commits a candidate never also acts, and lets the
/// field decide what Space means before typing it.
final class QuickAccessFieldEditor: NSTextView {
    private(set) var currentEventBeganWithMarkedText = false

    /// The field being edited, which is the editor's delegate.
    private var field: QuickAccessSearchField? { (delegate as AnyObject?) as? QuickAccessSearchField }

    /// An input method's first key gives marked text before any change is reported; it opens a folded search at
    /// once, so that the composition shows from its start.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        if hasMarkedText() { field?.onType?() }
    }

    /// Under the folded search's icon the editor takes no text cursor either.
    override func resetCursorRects() {
        guard field?.alphaValue != 0 else { return }
        super.resetCursorRects()
    }

    override func keyDown(with event: NSEvent) {
        currentEventBeganWithMarkedText = hasMarkedText()
        defer { currentEventBeganWithMarkedText = false }
        let keyCode = Int(event.keyCode)
        // A held Return or Escape has acted already; a composition's keys are the input method's even then.
        if event.isARepeat, !currentEventBeganWithMarkedText,
           [kVK_Return, kVK_ANSI_KeypadEnter, kVK_Escape].contains(keyCode) { return }
        if keyCode == kVK_Space, let field, field.handleSpace(in: self, isRepeat: event.isARepeat) { return }
        super.keyDown(with: event)
    }
}

enum QuickAccessEscapeAction: Equatable {
    case cancelComposition, cancelCommandReview, cancelQuestion, closeResultColumn, collapsePreview, clearQuery
    case foldSearch, closePanel
}

/// Escape handles only the top layer: composition, then the command review, whose card lies in the preview's place, then
/// the question a result column asks before a request goes to a cloud model, then the column of text beside the
/// preview, then the preview, then the query and filters, which folds the search with them, then an open search with
/// nothing in it, then the panel.
enum QuickAccessEscapePolicy {
    static func action(hasMarkedText: Bool, hasCommandReview: Bool = false, hasQuestion: Bool = false,
                       hasResultColumn: Bool = false, isPreviewExpanded: Bool = false, hasQuery: Bool,
                       hasFilters: Bool = false, hasList: Bool = false,
                       isSearchExpanded: Bool = false) -> QuickAccessEscapeAction {
        if hasMarkedText { return .cancelComposition }
        if hasCommandReview { return .cancelCommandReview }
        // A question cancels before its column closes: nothing is sent.
        if hasQuestion { return .cancelQuestion }
        if hasResultColumn { return .closeResultColumn }
        if isPreviewExpanded { return .collapsePreview }
        if hasQuery || hasFilters || hasList { return .clearQuery }
        return isSearchExpanded ? .foldSearch : .closePanel
    }
}
