import AppKit
import SwiftUI
import VisionKit

/// A view with Live Text over an image, which copies what is selected in it through Keeptide: VisionKit's own Copy
/// writes the pasteboard itself, and what it copied would come back as a new clip.
@MainActor
protocol LiveTextSelectionSource: AnyObject {
    /// Text is selected in the image.
    var canCopyLiveTextSelection: Bool { get }
    /// Copies the text selected in the image through Keeptide, or beeps with nothing selected.
    func copyLiveTextSelection()
}

/// How Keeptide tells Copy for Live Text, and finds the image it is meant for.
enum LiveTextKeys {
    /// Posted by the library's window as its first responder changes: an image marks a line only while it hasn't the
    /// keys.
    static let firstResponderDidChange = Notification.Name("LiveTextFirstResponderDidChange")

    /// ⌘C, known as the menu bar knows it: by what the key types with ⌘, which on a layout such as Russian or Dvorak –
    /// QWERTY ⌘ isn't what it types alone. Caps Lock, like the keypad's and the function key's flags, is no modifier a
    /// shortcut asks for.
    static func isCopy(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        return modifiers == .command && event.characters(byApplyingModifiers: .command)?.lowercased() == "c"
    }

    /// The image with Live Text that holds the window's first responder: VisionKit's view for selected text, once text
    /// in the image was clicked.
    @MainActor
    static func source(in window: NSWindow) -> LiveTextSelectionSource? {
        source(holding: window.firstResponder)
    }

    /// The image with Live Text that holds a responder, if any.
    @MainActor
    static func source(holding responder: AnyObject?) -> LiveTextSelectionSource? {
        var view = responder as? NSView
        while let current = view {
            if let source = current as? LiveTextSelectionSource { return source }
            view = current.superview
        }
        return nil
    }
}

/// Edit › Copy, where the standard Copy would reach text selected in an image's Live Text: it copies through Keeptide
/// while the image is in the key window, and is dimmed while the image is behind another window, such as quick
/// access's panel when nothing in it takes Copy, so that it never reaches VisionKit. Elsewhere Copy is the standard
/// one. AppKit brings the menu up to date as it opens, for the pointer, VoiceOver and Full Keyboard Access, but not
/// before it looks in it for a shortcut, such as one given to Copy in System Settings: Copy is also brought up to date
/// as the library's first responder changes and as a window becomes key. When Copy is chosen, where it would go is
/// worked out again, so one brought up to date earlier never copies the wrong thing.
@MainActor
final class LiveTextEditMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    static let shared = LiveTextEditMenu()
    static let copyIdentifier = NSUserInterfaceItemIdentifier("EditMenu-Copy")

    /// The menu bar's Edit menu.
    weak var editMenu: NSMenu?
    private var keyWindowObserver: NSObjectProtocol?

    init(notificationCenter: NotificationCenter = .default) {
        super.init()
        keyWindowObserver = notificationCenter.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                                           queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// What the standard Copy would go to: the first object along the key window's responder chain, and then the
    /// main window's, that takes `copy:`.
    var standardTarget: @MainActor () -> AnyObject? = {
        NSApp.target(forAction: #selector(NSText.copy(_:)), to: nil, from: nil) as AnyObject?
    }
    var keyWindow: @MainActor () -> NSWindow? = { NSApp.keyWindow }
    /// Sends the standard Copy down the responder chain.
    var sendStandardCopy: @MainActor (Any?) -> Void = { sender in
        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: sender)
    }

    /// Brings the Edit menu's Copy up to date.
    func refresh() {
        guard let editMenu else { return }
        menuNeedsUpdate(editMenu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let copy = menu.items.first(where: { $0.identifier == Self.copyIdentifier }) else { return }
        let reachesLiveText = liveText() != nil
        copy.target = reachesLiveText ? self : nil
        copy.action = reachesLiveText ? #selector(copyLiveText(_:)) : #selector(NSText.copy(_:))
    }

    /// The image the standard Copy would reach, and whether it is in the key window.
    private func liveText() -> (source: LiveTextSelectionSource, isInKeyWindow: Bool)? {
        let target = standardTarget()
        guard let source = LiveTextKeys.source(holding: target) else { return nil }
        let window = (target as? NSView)?.window
        return (source, window != nil && window === keyWindow())
    }

    /// Whether the standard Copy would be taken now, asked as AppKit asks the object it would go to.
    private func standardCopyIsEnabled() -> Bool {
        guard let target = standardTarget() else { return false }
        let probe = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        if let validation = target as? NSMenuItemValidation { return validation.validateMenuItem(probe) }
        if let validation = target as? NSUserInterfaceValidations { return validation.validateUserInterfaceItem(probe) }
        return true
    }

    @objc func copyLiveText(_ sender: Any?) {
        guard let found = liveText() else {
            // Brought up to date while the image had the keys, and something else has them now: the standard Copy,
            // where it would be taken.
            return standardCopyIsEnabled() ? sendStandardCopy(sender) : NSSound.beep()
        }
        guard found.isInKeyWindow else { return NSSound.beep() }
        found.source.copyLiveTextSelection()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(copyLiveText(_:)) else { return true }
        guard let found = liveText() else { return standardCopyIsEnabled() }
        return found.isInKeyWindow && found.source.canCopyLiveTextSelection
    }
}

/// An image with VisionKit's Live Text over it: text in it can be selected, looked up and translated, with the system's
/// button for it at the bottom right. Links and addresses in it aren't detected: their own menus would copy them to the
/// pasteboard themselves. The image is analyzed on this Mac once it has shown a moment, and nothing is kept of it.
/// Copy, from the image's menu, Edit › Copy or ⌘C in the library's window, copies through `onCopy`; the image itself
/// is not copied by Edit › Copy.
@MainActor
final class LiveTextImageView: NSView, LiveTextSelectionSource, ImageAnalysisOverlayViewDelegate {
    typealias Analyze = @MainActor (CGImage) async throws -> ImageAnalysis

    let imageView = NSImageView()
    let overlay = ImageAnalysisOverlayView()
    /// Copies text selected in the image.
    var onCopy: @MainActor (String) -> Void

    private let isSupported: Bool
    private let settle: Duration
    private let analyze: Analyze
    private var shown: CGImage?
    private var analysis: Task<Void, Never>?
    /// The line pointed at in the Extract Text column; the selection the image shows for its mark, as VisionKit gives
    /// it back; and the person's own selection, kept under the mark while one is in effect.
    private var markedLine: PointedLine?
    private var markedSelection: [NSRange] = []
    private var selectionBeforeMark: [Range<String.Index>]?
    /// The image's text, folded for matching lines, made again only as the text changes.
    private var foldedText: FoldedText?
    private weak var observedWindow: NSWindow?

    /// `isSupported` is whether this Mac can analyze images, `settle` how long an image shows before it is analyzed,
    /// so that moving through a list doesn't analyze every image passed, and `analyze` analyzes one.
    init(onCopy: @escaping @MainActor (String) -> Void, isSupported: Bool = ImageAnalyzer.isSupported,
         settle: Duration = .milliseconds(250), analyze: @escaping Analyze = LiveTextImageView.analyzeText) {
        self.onCopy = onCopy
        self.isSupported = isSupported
        self.settle = settle
        self.analyze = analyze
        super.init(frame: .zero)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.isEditable = false
        // The image view takes Copy too, which would copy the whole image. Edit › Copy is taken for Live Text already
        // (`LiveTextEditMenu`); the image view's own is off besides.
        imageView.allowsCutCopyPaste = false
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)
        overlay.autoresizingMask = [.width, .height]
        overlay.trackingImageView = imageView
        overlay.preferredInteractionTypes = .textSelection
        overlay.delegate = self
        imageView.addSubview(overlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private static let analyzer = ImageAnalyzer()

    /// Analyzes an image for its text, on this Mac.
    static func analyzeText(_ image: CGImage) async throws -> ImageAnalysis {
        try await analyzer.analyze(image, orientation: .up, configuration: ImageAnalyzer.Configuration([.text]))
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        overlay.frame = imageView.bounds
    }

    /// Shows an image, and analyzes it unless it shows already. An analysis waiting or under way for another image
    /// stops, and never reaches this one: both run on the main actor, so a stopped one can't land after it was stopped.
    func show(_ image: CGImage, pointSize: CGSize, accessibilityLabel: String) {
        imageView.setAccessibilityLabel(accessibilityLabel)
        guard image !== shown else { return }
        shown = image
        imageView.image = NSImage(cgImage: image, size: pointSize)
        // A selection belongs to the image it was made in.
        markedSelection = []
        selectionBeforeMark = nil
        overlay.analysis = nil
        analysis?.cancel()
        analysis = nil
        guard isSupported else { return }
        let analyze = analyze
        let settle = settle
        analysis = Task { [weak self] in
            if settle > .zero { try? await Task.sleep(for: settle) }
            guard !Task.isCancelled, let made = try? await analyze(image), !Task.isCancelled else { return }
            self?.overlay.analysis = made
            // A line pointed at while the image was analyzed is marked now.
            self?.applyMark()
        }
    }

    /// Stops an analysis waiting or under way, as the image goes.
    func stopAnalyzing() {
        analysis?.cancel()
        analysis = nil
    }

    /// What the person selected in the image: their own selection, while a line pointed at in the column is marked
    /// over it.
    private var selectionText: String {
        guard showsMark else { return overlay.hasActiveTextSelection ? overlay.selectedText : "" }
        let text = overlay.text
        let whole = text.startIndex..<text.endIndex
        return (selectionBeforeMark ?? []).map { String(text[$0.clamped(to: whole)]) }.filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    var canCopyLiveTextSelection: Bool { !selectionText.isEmpty }

    /// Marks a line of the image's text by selecting it, as the pointer rests on it in the Extract Text column, and
    /// gives the person's own selection back as it leaves. A line not found in the image marks nothing, nor does one
    /// while the person works in the image itself, and Copy takes what the person selected, not the mark.
    func mark(_ line: PointedLine?) {
        guard line != markedLine else { return }
        markedLine = line
        applyMark()
    }

    /// The selection the image shows, as ranges of its text in UTF-16.
    private var shownSelection: [NSRange] {
        let text = overlay.text
        return overlay.selectedRanges.map { NSRange($0, in: text) }
    }

    /// The mark is what the image shows selected: a selection made since is the person's.
    private var showsMark: Bool { !markedSelection.isEmpty && shownSelection == markedSelection }

    /// VisionKit's view for selected text has the keys.
    private var hasTheKeys: Bool { LiveTextKeys.source(holding: window?.firstResponder) === self }

    private func applyMark() {
        if selectionBeforeMark != nil, !markedSelection.isEmpty, !showsMark {
            // The image shows another selection than the mark. One is the person's, which stays: the mark is given up.
            // None, as when VisionKit cleared it, leaves theirs to come back.
            if overlay.hasActiveTextSelection { selectionBeforeMark = nil }
            markedSelection = []
        }
        let wanted = hasTheKeys ? nil : markedLine.flatMap { range(of: $0) }
        if let wanted {
            if selectionBeforeMark == nil { selectionBeforeMark = overlay.selectedRanges }
            overlay.selectedRanges = [wanted]
            markedSelection = shownSelection
        } else if let before = selectionBeforeMark {
            overlay.selectedRanges = before
            selectionBeforeMark = nil
            markedSelection = []
        }
    }

    /// Where a line is in the image's text, folded once for each text.
    private func range(of line: PointedLine) -> Range<String.Index>? {
        let text = overlay.text
        if foldedText?.text != text { foldedText = FoldedText(text) }
        return foldedText.flatMap { Self.range(of: line, in: $0) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let observedWindow {
            NotificationCenter.default.removeObserver(self, name: LiveTextKeys.firstResponderDidChange,
                                                      object: observedWindow)
        }
        observedWindow = nil
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        observedWindow = window
        NotificationCenter.default.addObserver(self, selector: #selector(firstResponderDidChange(_:)),
                                               name: LiveTextKeys.firstResponderDidChange, object: window)
    }

    /// The keys came to the image or left it: the mark goes while the person works there, and comes back after.
    @objc private func firstResponderDidChange(_ notification: Notification) {
        applyMark()
    }

    /// Where a line is in the image's text, by its characters, whatever spaces, line breaks and case are between and
    /// in them: the Extract Text column and Live Text read the image apart, and may space it otherwise, as between
    /// Chinese and Latin text. A match that is a whole line of the image's text comes first, then one that neither
    /// starts nor ends inside a Latin word or a number, then any; of those, the one at the line's place among the
    /// column's lines with the same words, or the last.
    static func range(of line: PointedLine, in text: String) -> Range<String.Index>? {
        range(of: line, in: FoldedText(text))
    }

    /// The image's text without its spaces, a character at a time folded for case and width, and where each is.
    struct FoldedText {
        let text: String
        let positions: [String.Index]
        let characters: [String]

        init(_ text: String) {
            self.text = text
            var positions: [String.Index] = []
            var characters: [String] = []
            for index in text.indices where !text[index].isWhitespace {
                positions.append(index)
                characters.append(Self.fold(text[index]))
            }
            self.positions = positions
            self.characters = characters
        }

        /// A character as lines are matched by: whatever its case and width, as recognizers differ in both.
        static func fold(_ character: Character) -> String {
            String(character).folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        }
    }

    static func range(of line: PointedLine, in folded: FoldedText) -> Range<String.Index>? {
        let text = folded.text
        let positions = folded.positions
        let characters = folded.characters
        let wanted = line.text.filter { !$0.isWhitespace }.map(FoldedText.fold)
        guard !wanted.isEmpty, characters.count >= wanted.count else { return nil }
        let matches = (0...(characters.count - wanted.count))
            .filter { characters[$0..<($0 + wanted.count)].elementsEqual(wanted) }
            .map { positions[$0]..<text.index(after: positions[$0 + wanted.count - 1]) }
        let wholeLines = matches.filter { isWholeLine($0, in: text) }
        let bounded = matches.filter { isBounded($0, in: text) }
        let best = !wholeLines.isEmpty ? wholeLines : !bounded.isEmpty ? bounded : matches
        guard !best.isEmpty else { return nil }
        return best[min(line.occurrence, best.count - 1)]
    }

    /// Nothing but spaces is beside the range on its line of the text.
    private static func isWholeLine(_ range: Range<String.Index>, in text: String) -> Bool {
        let before = text[..<range.lowerBound].reversed().prefix { !$0.isNewline }
        let after = text[range.upperBound...].prefix { !$0.isNewline }
        return before.allSatisfy(\.isWhitespace) && after.allSatisfy(\.isWhitespace)
    }

    /// The range neither starts nor ends inside a Latin word or a number. Chinese and Japanese have no spaces to tell.
    private static func isBounded(_ range: Range<String.Index>, in text: String) -> Bool {
        func isWordCharacter(_ character: Character) -> Bool {
            character.isASCII && (character.isLetter || character.isNumber)
        }
        let first = text[range.lowerBound]
        let last = text[text.index(before: range.upperBound)]
        let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
        let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
        if isWordCharacter(first), let before, isWordCharacter(before) { return false }
        if isWordCharacter(last), let after, isWordCharacter(after) { return false }
        return true
    }

    func copyLiveTextSelection() {
        let text = selectionText
        guard !text.isEmpty else { return NSSound.beep() }
        onCopy(text)
    }

    // MARK: ImageAnalysisOverlayViewDelegate

    /// The image's menu: its Copy, which VisionKit sends to its own view, copies through Keeptide; the rest is
    /// VisionKit's.
    func overlayView(_ overlayView: ImageAnalysisOverlayView, updatedMenuFor menu: NSMenu, for event: NSEvent,
                     at point: CGPoint) -> NSMenu {
        takeCopy(in: menu)
        return menu
    }

    /// The menu again as it opens, in case VisionKit changed it after giving it here.
    func overlayView(_ overlayView: ImageAnalysisOverlayView, willOpen menu: NSMenu) {
        takeCopy(in: menu)
    }

    private func takeCopy(in menu: NSMenu) {
        for item in menu.items where item.action == #selector(NSText.copy(_:)) {
            item.target = self
            item.action = #selector(copyFromMenu(_:))
        }
    }

    @objc private func copyFromMenu(_ sender: Any?) {
        copyLiveTextSelection()
    }
}

extension LiveTextImageView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(copyFromMenu(_:)) else { return true }
        return canCopyLiveTextSelection
    }
}

/// An image with Live Text over it, for SwiftUI: what is selected in it is copied with `onCopy`.
struct LiveTextImage: NSViewRepresentable {
    let image: CGImage
    /// The image's size in points, as it is drawn at its actual size.
    let pointSize: CGSize
    let accessibilityLabel: String
    let onCopy: @MainActor (String) -> Void
    /// The line pointed at in the Extract Text column, marked on the image.
    var markedLine: PointedLine?

    func makeNSView(context: Context) -> LiveTextImageView {
        LiveTextImageView(onCopy: onCopy)
    }

    func updateNSView(_ view: LiveTextImageView, context: Context) {
        view.onCopy = onCopy
        view.show(image, pointSize: pointSize, accessibilityLabel: accessibilityLabel)
        view.mark(markedLine)
    }

    static func dismantleNSView(_ view: LiveTextImageView, coordinator: ()) {
        view.stopAnalyzing()
    }
}
