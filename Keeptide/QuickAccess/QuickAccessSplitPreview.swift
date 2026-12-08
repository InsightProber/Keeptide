import AppKit
import SwiftUI

/// The preview with the text recognized in an image beside it, on the card's tray: the image on the left, the text on
/// the right, with a thin line between them and nothing of their own under either. Where the card is narrow, the text
/// goes under the image.
struct QuickAccessSplitPreview: View {
    /// Narrower than this, the columns go one above the other. The split card is the plain preview's, at most 760 pt
    /// wide, so its columns stand side by side, each about half of it, unless the screen is narrow.
    static let sideBySideWidth: CGFloat = 560

    let preview: PreviewContent?
    /// The app the image was copied from, when it is known.
    let applicationName: String?
    let column: TextColumn
    let ref: ContentRef
    /// Whether the text in the column is what the latest recognition just made.
    let isJustMade: Bool
    /// Whether answering a question the column shows keeps the answer.
    var keepsAnswer = true
    /// Where the column's text is made, or was.
    let engine: ColumnEngine
    /// What the result the column shows took, and about what that cost; nil for none to say.
    let usage: String?
    let onCommand: (QuickAccessCommand) -> Void
    /// Copies what the text's own Copy takes: the selection, or all of it.
    let onCopy: (String) -> Void
    /// Whether a person may choose the engine that makes the text: the column's subtitle is then the menu of engines.
    var choosesEngine = false
    /// Where the column's subtitle is, in the band, as it is laid out: the engine menu opens below it.
    var onEngineSubtitleMoved: (CGRect) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether the text has faded in beside the image: the one movement as the preview splits.
    @State private var showsText = false

    var body: some View {
        GeometryReader { geometry in
            let sideBySide = geometry.size.width >= Self.sideBySideWidth
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                ImageColumn(preview: preview, applicationName: applicationName, isScanning: column.isScanning)
                Group {
                    ColumnDivider(vertical: sideBySide)
                    // A column of its own for each image: the text and its selection never carry over.
                    TextInImageColumn(column: column, pixelSize: preview?.pixelSize, isJustMade: isJustMade,
                                      keepsAnswer: keepsAnswer, engine: engine, usage: usage, onCommand: onCommand,
                                      onCopy: onCopy, choosesEngine: choosesEngine,
                                      onEngineSubtitleMoved: onEngineSubtitleMoved)
                        .id(ref)
                }
                .opacity(showsText || reduceMotion ? 1 : 0)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showsText = true }
        }
    }
}

/// A result column's subtitle: where its text is made, or was, and how that went. Where a person may choose the engine,
/// it is the menu of engines, as the translation's title is the menu of languages: "Translated on this Mac ⌄". While
/// the column reads what was kept, an empty line keeps its place.
struct ColumnSubtitle: View {
    let text: String
    let choosesEngine: Bool
    /// What the menu does, as its help tag and VoiceOver say it.
    let help: String
    let hint: String
    let identifier: String
    let onChoose: () -> Void
    /// Where the subtitle is, as it is laid out, while it is the menu: the menu opens below it.
    let onMoved: (CGRect) -> Void

    var body: some View {
        if choosesEngine, !text.isEmpty {
            Button(action: onChoose) {
                // The chevron follows the last word where the words wrap, never on a line of its own.
                Text("\(text)\u{00A0}\(Text(Image(systemName: "chevron.down")).font(.system(size: 7, weight: .bold)))")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(text)
            .accessibilityHint(hint)
            .accessibilityIdentifier(identifier)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onMoved($0) }
        } else {
            words.accessibilityHidden(text.isEmpty)
        }
    }

    private var words: some View {
        Text(text.isEmpty ? " " : text).font(.system(size: 11)).foregroundStyle(.secondary)
    }
}

/// Why a recognition or a translation that just ended left its column without new text, said to VoiceOver as it ends:
/// there is none, or why it failed, and whether that left what was made before. The panel asks on every change it
/// sees, and not the column's view: SwiftUI doesn't always deliver a view's `onChange`. The Library asks from a view of
/// its own (`LibraryResultColumnAnnouncer`), on every change of what its column shows or of the ending it shows. An ending is told by `ending`,
/// the latest job's while the column shows it. What the column says of an ending, `words`, is said once, as it
/// changes: a new ending, or the same one in other words, as when text it made can't be kept. What the column shows
/// as it begins to show a clip, as the panel opens or the selection comes to it, is only shown, even once it has read
/// what it needs (`isRead`); so is an ending that isn't the latest.
struct ResultColumnEndings {
    /// The clip the column shows, and the ending it showed as it began to show it.
    private var shown: (ref: ContentRef, ending: UUID?)?
    /// What the column last showed of the clip once it had read what it needs: the ending and its words. Nil while it
    /// still reads, as it began to show the clip.
    private var known: (ending: UUID?, words: String?)?
    /// The ending said last, and what was said of it.
    private var said: (ending: UUID, words: String)?

    /// The words for the column now shown, if any; it remembers what the column shows.
    mutating func words(for column: (ref: ContentRef, ending: UUID?, words: String?, isRead: Bool)?,
                        isOpen: Bool) -> String? {
        guard let column else {
            shown = nil
            known = nil
            return nil
        }
        let now = (ending: column.ending, words: column.words)
        guard isOpen, let before = shown, before.ref == column.ref else {
            shown = (column.ref, column.ending)
            known = column.isRead ? now : nil
            return nil
        }
        guard column.isRead else { return nil }
        let was = known
        known = now
        // Read as the column began to show the clip, an ending it had then is only shown.
        if was == nil, now.ending == before.ending { return nil }
        if let was, was == now { return nil }
        guard let ending = now.ending, let words = now.words,
              said?.ending != ending || said?.words != words else { return nil }
        said = (ending, words)
        return words
    }

    /// Forgets what the column showed and what was said, as the panel closes.
    mutating func reset() {
        shown = nil
        known = nil
        said = nil
    }
}

extension TextColumn {
    /// What VoiceOver hears of the column as a recognition ends here without new text; nil where the text speaks for
    /// itself.
    var endingWords: String? {
        switch self {
        case .noText: TextColumnWords.noText
        case .failed(let error): error.message
        case .failedAgain(let kept, let error): TextColumnWords.failedAgain(leaving: kept, because: error)
        case .loading, .notStarted, .asking, .recognizing, .text, .unsaved: nil
        }
    }

    /// Whether the column has read what it needs to show.
    var isRead: Bool { self != .loading }

    /// Whether the subtitle names the engine that makes, or made, what the column shows, and so can be its menu: not
    /// while the column reads what was kept, nor while it asks before sending, when it says nothing was sent.
    var namesItsEngine: Bool {
        switch self {
        case .loading, .asking: false
        case .notStarted, .recognizing, .text, .unsaved, .noText, .failed, .failedAgain: true
        }
    }
}

/// The text column's own words, as the column and its subtitle say them.
enum TextColumnWords {
    /// What the subtitle does where it is the menu of engines.
    static let engineMenuHelp = "Extract the text with another engine"
    static let engineMenuHint = "Chooses the engine to extract the text with."
    static let title = "Text in Image"
    static let extract = "Extract Text"
    static let noText = "No text found in this image."
    static let notSaved = "The text couldn't be saved."
    static let tryAgain = "Try Again"
    static let unreadableImage = "This image couldn't be read."

    /// What the column says as recognizing an image again comes to nothing and leaves what it had, its text or that it
    /// had none: that the recognition failed, or, where the item became unavailable meanwhile, as when it went to
    /// Recently Deleted, that.
    static func failedAgain(leaving kept: TextColumn, because error: GenerationError) -> String {
        let what = error.kind == .contentUnavailable ? error.message : "Couldn't recognize the text again."
        switch kept {
        case .text, .unsaved: return what + " The earlier text is unchanged."
        case .loading, .notStarted, .asking, .recognizing, .noText, .failed, .failedAgain: return what
        }
    }

    static func subtitle(for column: TextColumn, engine: ColumnEngine) -> String {
        switch column {
        case .recognizing(let snapshot) where snapshot.phase == .queued: "Waiting to recognize \(engine.phrase)…"
        // Sent, a request waits for the provider to take it; this Mac's text comes whole once it is made.
        case .recognizing(let snapshot) where snapshot.phase == .waiting && snapshot.info == nil:
            engine.sending ?? "Recognizing \(engine.phrase)…"
        case .recognizing: "Recognizing \(engine.phrase)…"
        case .text(let text, let keepsLineBreaks, _), .unsaved(let text, let keepsLineBreaks):
            "Recognized \(engine.phrase), \(amount(of: text, keepingLineBreaks: keepsLineBreaks))"
        case .noText: "Recognized \(engine.phrase)"
        case .failedAgain(let kept, _): subtitle(for: kept, engine: engine)
        case .asking: QuestionWords.notSent
        // Until the column has read what the store kept, it can't say what made what it will show.
        case .loading: ""
        case .notStarted, .failed: engine.title
        }
    }

    /// The subtitle, with what the result it shows took after it, where there is `usage` to say.
    static func subtitle(for column: TextColumn, engine: ColumnEngine, usage: String?) -> String {
        let words = subtitle(for: column, engine: engine)
        return usage.map { "\(words), \($0)" } ?? words
    }

    /// What the column is called to VoiceOver, with where its text is made: "Text in Image, on this Mac".
    static func spokenTitle(engine: ColumnEngine) -> String { "\(title), \(engine.phrase)" }

    /// "Recognizing text in a 2,880 × 1,800 image…", or without the size when it isn't one an image could have.
    static func recognizing(pixelSize: CGSize?) -> String {
        guard let pixelSize, let width = wholePixels(pixelSize.width), let height = wholePixels(pixelSize.height) else {
            return "Recognizing text in the image…"
        }
        return "Recognizing text in a \(width.formatted()) × \(height.formatted()) image…"
    }

    /// "1 line", "5 lines", or with the lines joined, "1 paragraph", "3 paragraphs": the lines with text in them.
    static func amount(of text: String, keepingLineBreaks: Bool) -> String {
        let count = text.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }.count
        let noun = switch (keepingLineBreaks, count == 1) {
        case (true, true): "line"
        case (true, false): "lines"
        case (false, true): "paragraph"
        case (false, false): "paragraphs"
        }
        return "\(count.formatted()) \(noun)"
    }

    /// A side of an image in whole pixels, or nil where it is none an image could have.
    static func wholePixels(_ side: CGFloat) -> Int? {
        guard side.isFinite, side >= 1, side <= CGFloat(Int32.max) else { return nil }
        return Int(side.rounded())
    }
}

extension TextColumn {
    /// Recognition is waiting or under way: it can be stopped.
    var isRecognizing: Bool {
        if case .recognizing = self { return true }
        return false
    }

    /// Recognition is under way, not waiting for its turn.
    var isScanning: Bool {
        if case .recognizing(let snapshot) = self { return snapshot.phase != .queued }
        return false
    }

    /// The latest recognition failed, whether or not it left text from before, or found no text: it can be tried
    /// again.
    var offersTryAgain: Bool {
        switch self {
        case .failed, .failedAgain, .noText: true
        case .loading, .notStarted, .asking, .recognizing, .text, .unsaved: false
        }
    }

    /// Why the latest recognition failed, whether or not it left text from before; nil while it didn't.
    var failure: GenerationError? {
        switch self {
        case .failed(let error), .failedAgain(_, let error): error
        default: nil
        }
    }
}

extension PreviewContent {
    /// The size of the whole picture, for an image.
    var pixelSize: CGSize? {
        if case .image(_, let pixelSize) = self { return pixelSize }
        return nil
    }
}

/// The image on the tray, under its title and where it came from. While its text is recognized, a thin line in the
/// accent colour passes down over it, and holds still with Reduce Motion. In place of an image that can't be shown, the
/// column says why.
private struct ImageColumn: View {
    let preview: PreviewContent?
    let applicationName: String?
    let isScanning: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Image").font(.system(size: 12, weight: .bold))
            // Its line keeps its place, read by VoiceOver only when it says something.
            Text(subtitle ?? " ").font(.system(size: 11)).foregroundStyle(.secondary)
                .accessibilityHidden(subtitle == nil)
            Group {
                if case .image(let image, _)? = preview {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay { if isScanning { ScanLine().clipShape(RoundedRectangle(cornerRadius: 8)) } }
                        .accessibilityLabel(applicationName.map { "Image, from \($0)" } ?? "Image")
                } else if case .failed(let refusal)? = preview {
                    message(refusal.message)
                } else if preview == nil {
                    ProgressView().controlSize(.small)
                } else {
                    message(TextColumnWords.unreadableImage)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("QuickAccessSplitImage")
    }

    /// Why the image isn't shown, where it would be.
    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: 14)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// "From Preview, 2,880 × 1,800", or nil when neither is known.
    private var subtitle: String? {
        var parts: [String] = []
        if let applicationName { parts.append("From \(applicationName)") }
        if let size = preview?.pixelSize, let width = TextColumnWords.wholePixels(size.width),
           let height = TextColumnWords.wholePixels(size.height) {
            parts.append("\(width.formatted()) × \(height.formatted())")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// The accent line that passes down over an image while its text is recognized.
private struct ScanLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            GeometryReader { geometry in
                let period = 1.6
                let phase = reduceMotion ? 1 / 3
                    : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .offset(y: geometry.size.height * phase)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The line between the columns: 1 pt, white at 8 percent in dark mode, or with Increase Contrast at 25 percent.
struct ColumnDivider: View {
    let vertical: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let strength = contrast == .increased ? 0.25 : 0.08
        let color = colorScheme == .dark ? Color.white.opacity(strength) : Color.black.opacity(strength * 0.75)
        Group {
            if vertical {
                color.frame(width: 1).padding(.top, 8).padding(.bottom, 20)
            } else {
                color.frame(height: 1).padding(.horizontal, 24)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The text recognized in the image, under its title and how it was made, or what stands for it: an offer to extract
/// it, the recognition under way, or why there is none. One display shows the text from the moment recognition starts
/// until it is made, so the text is typed out as it comes and VoiceOver hears the recognition start and end; text kept
/// from before, or brought back by stopping a recognition, shows at once. Why a recognition found no text, or none
/// could be made or kept, the surface showing it says as it ends (`ResultColumnEndings`). The column is the image's own:
/// another image has another column. Quick access and the Library each say what the column's keys do and what it is
/// called, and the Library puts its buttons at the end of the column's title.
struct TextInImageColumn<Accessory: View>: View {
    let column: TextColumn
    let pixelSize: CGSize?
    /// Whether what the column shows is how the latest recognition of its image just ended.
    let isJustMade: Bool
    /// What the column and its Extract Text are called to assistive apps and UI tests, and what the names of its
    /// question's controls begin with.
    struct Identifiers {
        let column: String
        let extract: String
        var question = "QuickAccess"
        var engine = "QuickAccessTextInImageEngine"
    }

    let identifiers: Identifiers
    let onCommand: (QuickAccessCommand) -> Void
    let onCopy: (String) -> Void
    /// Takes a key pressed in the column's text before the text does: true when it took it.
    let onKeyDown: @MainActor (NSEvent) -> Bool
    /// Hears the line of the text under the pointer, where the surface marks it on the image.
    let onHoverLine: (@MainActor (PointedLine?) -> Void)?
    /// What stands at the end of the column's title.
    let accessory: Accessory
    /// Whether answering a question the column shows keeps the answer.
    let keepsAnswer: Bool
    /// Where the column's text is made, or was.
    let engine: ColumnEngine
    /// What the result the column shows took, and about what that cost; nil for none to say.
    let usage: String?
    /// Whether a person may choose the engine that makes the text: the subtitle is then the menu of engines.
    let choosesEngine: Bool
    /// Where the subtitle is, as it is laid out, while it is the menu of engines: the menu opens below it.
    let onEngineSubtitleMoved: (CGRect) -> Void
    /// The key that answers the column's question as its default button does.
    let questionKey: SendQuestionView.DefaultKey
    /// Whether the recognition has run long enough to say what it is doing.
    @State private var saysWhatItDoes = false

    init(column: TextColumn, pixelSize: CGSize?, isJustMade: Bool, keepsAnswer: Bool = true,
         engine: ColumnEngine, usage: String?, identifiers: Identifiers,
         onCommand: @escaping (QuickAccessCommand) -> Void, onCopy: @escaping (String) -> Void,
         onKeyDown: @escaping @MainActor (NSEvent) -> Bool, onHoverLine: (@MainActor (PointedLine?) -> Void)? = nil,
         questionKey: SendQuestionView.DefaultKey = .returnKey, choosesEngine: Bool = false,
         onEngineSubtitleMoved: @escaping (CGRect) -> Void = { _ in }, @ViewBuilder accessory: () -> Accessory) {
        self.column = column
        self.pixelSize = pixelSize
        self.isJustMade = isJustMade
        self.keepsAnswer = keepsAnswer
        self.engine = engine
        self.usage = usage
        self.identifiers = identifiers
        self.onCommand = onCommand
        self.onCopy = onCopy
        self.onKeyDown = onKeyDown
        self.onHoverLine = onHoverLine
        self.questionKey = questionKey
        self.choosesEngine = choosesEngine
        self.onEngineSubtitleMoved = onEngineSubtitleMoved
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(TextColumnWords.title).font(.system(size: 12, weight: .bold))
                    ColumnSubtitle(text: TextColumnWords.subtitle(for: column, engine: engine, usage: usage),
                                   choosesEngine: choosesEngine && column.namesItsEngine,
                                   help: TextColumnWords.engineMenuHelp,
                                   hint: TextColumnWords.engineMenuHint, identifier: identifiers.engine,
                                   onChoose: { onCommand(.chooseEngine) }, onMoved: onEngineSubtitleMoved)
                }
                Spacer(minLength: 0)
                accessory
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TextColumnWords.spokenTitle(engine: engine))
        .accessibilityIdentifier(identifiers.column)
        .task(id: column.isScanning) {
            saysWhatItDoes = false
            guard column.isScanning else { return }
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { saysWhatItDoes = true }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            if saysWhatItDoes, case .recognizing(let snapshot) = column, !snapshot.hasText {
                Text(TextColumnWords.recognizing(pixelSize: pixelSize))
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            // Recognizing again failed: what the column had stays, under why.
            if case .failedAgain(let kept, let error) = column {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(TextColumnWords.failedAgain(leaving: kept, because: error))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(error.shownMessage)
                    TryAgainButton(title: TextColumnWords.tryAgain, help: "\(TextColumnWords.tryAgain) (⇧⌘T)",
                                   notBefore: error.notBefore) { onCommand(.extractText) }
                    if let action = FailureAction(error) { FailureActionButton(action: action, onCommand: onCommand) }
                }
            }
            // The one display, in the same place while the recognition runs and once its text is made.
            if let shown {
                StreamingTextView(text: shown.text, mode: shown.mode,
                                  announcements: .init(start: "Recognizing text", finish: "Text recognized"),
                                  allowsCopyingAll: shown.mode != .writing && shown.isWhole,
                                  onCopy: { [onCopy] in onCopy($0) },
                                  onKeyDown: onKeyDown, onHoverLine: onHoverLine)
            }
            switch column {
            case .loading:
                ProgressView().controlSize(.small)
            case .notStarted:
                Button { onCommand(.extractText) } label: {
                    HStack(spacing: 8) {
                        Text(TextColumnWords.extract)
                        ReviewKeycap(symbol: "⇧⌘T")
                    }
                }
                .buttonStyle(TrayCapsuleButtonStyle())
                .accessibilityLabel(TextColumnWords.extract)
                .accessibilityIdentifier(identifiers.extract)
                .help("\(TextColumnWords.extract) (⇧⌘T)")
            case .asking(let question):
                SendQuestionView(question: question, keepsAnswer: keepsAnswer, identifierPrefix: identifiers.question,
                                 onCommand: onCommand, defaultKey: questionKey)
            case .unsaved, .failedAgain(.unsaved, _):
                Text(TextColumnWords.notSaved).font(.system(size: 11)).foregroundStyle(.secondary)
            case .noText:
                Text(TextColumnWords.noText).font(.system(size: 14)).foregroundStyle(.secondary)
                // The image can be read again, whole: one read scaled down in the background may have text after all.
                Button(TextColumnWords.tryAgain) { onCommand(.extractText) }
                    .buttonStyle(TrayCapsuleButtonStyle())
                    .help("\(TextColumnWords.tryAgain) (⇧⌘T)")
            case .failedAgain(.noText, _):
                Text(TextColumnWords.noText).font(.system(size: 14)).foregroundStyle(.secondary)
            case .failed(let error):
                Text(error.shownMessage).font(.system(size: 14)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    // The column shows only for an image listed now, so it may have come back since.
                    TryAgainButton(title: TextColumnWords.tryAgain, help: "\(TextColumnWords.tryAgain) (⇧⌘T)",
                                   notBefore: error.notBefore) { onCommand(.extractText) }
                    if let action = FailureAction(error) { FailureActionButton(action: action, onCommand: onCommand) }
                }
            case .recognizing, .text, .failedAgain:
                EmptyView()
            }
        }
    }

    /// The text the display shows, how: typed out while it is made, then finished, or at once, and whether it is whole,
    /// so that copying it all, with nothing selected, takes it. Part of a text is copied by selecting it.
    private var shown: (text: String, mode: StreamingTextDisplay.Mode, isWhole: Bool)? {
        switch column {
        case .recognizing(let snapshot):
            let mode = StreamingTextDisplay.Mode(snapshot.phase)
            // A recognition that found nothing has nothing to finish; why there is no text is said instead.
            return (snapshot.text(), mode == .finishing && !snapshot.hasText ? .still : mode,
                    snapshot.phase == .finished(.completed))
        case .text(let text, _, let status):
            return (text, isJustMade ? .finishing : .still, status == .complete)
        case .unsaved(let text, _):
            // Recognition on this Mac ends whole or not at all.
            return (text, isJustMade ? .finishing : .still, true)
        // What a failed recognition left, as it was: not typed out again.
        case .failedAgain(.text(let text, _, let status), _):
            return (text, .still, status == .complete)
        case .failedAgain(.unsaved(let text, _), _):
            return (text, .still, true)
        case .loading, .notStarted, .asking, .noText, .failed, .failedAgain:
            return nil
        }
    }
}

extension TextInImageColumn where Accessory == EmptyView {
    /// The column in quick access, whose text takes the panel's keys.
    init(column: TextColumn, pixelSize: CGSize?, isJustMade: Bool, keepsAnswer: Bool = true,
         engine: ColumnEngine, usage: String?, onCommand: @escaping (QuickAccessCommand) -> Void,
         onCopy: @escaping (String) -> Void, choosesEngine: Bool = false,
         onEngineSubtitleMoved: @escaping (CGRect) -> Void = { _ in }) {
        self.init(column: column, pixelSize: pixelSize, isJustMade: isJustMade, keepsAnswer: keepsAnswer,
                  engine: engine, usage: usage,
                  identifiers: .init(column: "QuickAccessTextInImage", extract: "QuickAccessExtractText"),
                  onCommand: onCommand, onCopy: onCopy,
                  onKeyDown: { PreviewTextKeys.handle($0, hasMarkedText: false, onCommand: onCommand) },
                  choosesEngine: choosesEngine, onEngineSubtitleMoved: onEngineSubtitleMoved,
                  accessory: { EmptyView() })
    }
}

extension TranslationColumnView where Accessory == EmptyView {
    /// The column in quick access, whose text takes the panel's keys.
    init(column: TranslationColumn, target: Locale.Language, nextTarget: Locale.Language?, isJustMade: Bool,
         keepsAnswer: Bool = true, engine: ColumnEngine, titleEngine: ColumnEngine, usage: String?,
         onCommand: @escaping (QuickAccessCommand) -> Void,
         onCopy: @escaping (String) -> Void, onLanguageTitleMoved: @escaping (CGRect) -> Void,
         choosesEngine: Bool = false, onEngineSubtitleMoved: @escaping (CGRect) -> Void = { _ in }) {
        self.init(column: column, target: target, nextTarget: nextTarget, isJustMade: isJustMade,
                  keepsAnswer: keepsAnswer, engine: engine, titleEngine: titleEngine, usage: usage,
                  identifiers: .init(column: "QuickAccessTranslation", translate: "QuickAccessTranslate",
                                     language: "QuickAccessTranslationLanguage"),
                  onCommand: onCommand, onCopy: onCopy, onLanguageTitleMoved: onLanguageTitleMoved,
                  onKeyDown: { PreviewTextKeys.handle($0, hasMarkedText: false, onCommand: onCommand) },
                  choosesEngine: choosesEngine, onEngineSubtitleMoved: onEngineSubtitleMoved,
                  accessory: { EmptyView() })
    }
}

/// What a result column asks before a request of the person's goes to a cloud model, in the column itself: Send, the
/// default unless the text looks like it holds a credential, or Don't Send. Its `defaultKey`, Return in quick access
/// and ⌘Return in the Library, answers as the default button does, and Escape answers Don't Send; nothing is sent
/// until the person sends it.
struct SendQuestionView: View {
    let question: SendQuestion
    /// Whether "Don't ask again" is on.
    let keepsAnswer: Bool
    /// What the names of its controls begin with, for assistive apps and UI tests: "QuickAccess" or "Library".
    let identifierPrefix: String
    let onCommand: (QuickAccessCommand) -> Void
    /// The key that answers as the default button does: Return in quick access, and ⌘Return in the Library, whose
    /// Return belongs to the text being edited.
    enum DefaultKey {
        case returnKey, commandReturn

        var symbol: String { self == .returnKey ? "⏎" : "⌘⏎" }
        var name: String { self == .returnKey ? "Return" : "⌘Return" }
    }

    var defaultKey = DefaultKey.returnKey

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.title).font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let warning = question.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundStyle(.orange)
            }
            Text(question.message).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let cost = question.cost {
                Text(cost).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if let dontAskAgain = question.dontAskAgain {
                Toggle(dontAskAgain, isOn: Binding(get: { keepsAnswer }, set: { onCommand(.keepAnswer($0)) }))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .accessibilityIdentifier("\(identifierPrefix)KeepAnswer")
            }
            HStack(spacing: 8) {
                answer(QuestionWords.dontSend, sends: false, identifier: "\(identifierPrefix)CancelSending")
                answer(QuestionWords.send, sends: true, identifier: "\(identifierPrefix)Send")
            }
            .padding(.top, 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifierPrefix)SendQuestion")
    }

    /// A button that answers the question, with the key that answers as it does: the default key for the default one,
    /// and Escape for Don't Send.
    private func answer(_ title: String, sends: Bool, identifier: String) -> some View {
        let isDefault = sends == question.sendIsDefault
        let key: String? = isDefault ? defaultKey.symbol : sends ? nil : "esc"
        return Button { onCommand(.answerQuestion(send: sends)) } label: {
            HStack(spacing: 8) {
                Text(title).fontWeight(isDefault ? .semibold : .regular)
                if let key { ReviewKeycap(symbol: key) }
            }
        }
        .buttonStyle(TrayCapsuleButtonStyle())
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .help(isDefault ? "\(title) (\(defaultKey.name))" : sends ? title : "\(title) (Esc)")
    }
}

/// The words a result column's question says.
enum QuestionWords {
    static let send = "Send"
    /// The Library's Item menu says it too.
    static let dontSend = "Don't Send"
    /// The column's subtitle while it asks.
    static let notSent = "Not sent yet"
}

/// What sets right a request that failed, as a capsule beside Try Again.
struct FailureActionButton: View {
    let action: FailureAction
    let onCommand: (QuickAccessCommand) -> Void

    var body: some View {
        Button(action.title) { onCommand(action.command) }
            .buttonStyle(TrayCapsuleButtonStyle())
            .help(action.help)
    }
}

/// A column's Try Again. After a request turned away for too many requests, it can't be pressed until trying again
/// may help, and says beside it how long is left, as the clock runs.
struct TryAgainButton: View {
    let title: String
    let help: String
    /// When trying again may help; nil where it may now.
    let notBefore: Date?
    let action: () -> Void

    var body: some View {
        if let notBefore {
            TimelineView(RetryCountdown.Schedule(end: notBefore)) { context in
                row(left: RetryCountdown.left(until: notBefore, at: context.date))
            }
        } else {
            row(left: nil)
        }
    }

    private func row(left: Duration?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button(title, action: action)
                .buttonStyle(TrayCapsuleButtonStyle())
                .disabled(left != nil)
                .help(help)
            if let left {
                Text("in \(RetryCountdown.clock(left))")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel(RetryCountdown.spoken(left))
            }
        }
    }
}

extension GenerationError {
    /// How long is left at `now` before trying again may help, after the provider turned the request away for too many
    /// requests and said how long to wait; nil where it may help now.
    func waitLeft(at now: Date) -> Duration? {
        notBefore.flatMap { RetryCountdown.left(until: $0, at: now) }
    }
}

/// How long is left before trying again may help, after a request turned away for too many requests.
enum RetryCountdown {
    /// The longest wait a countdown says, as a provider's own is kept to it too: a day.
    static let longest = TimeInterval(GenerationError.longestWait)

    /// How long is left until `end`, in whole seconds rounded up, and at most `longest`; nil once it has come.
    static func left(until end: Date, at now: Date) -> Duration? {
        let seconds = min(end.timeIntervalSince(now), longest).rounded(.up)
        return seconds > 0 ? .seconds(Int64(seconds)) : nil
    }

    /// As a clock shows it: "0:17", "2:05", "1:02:05". In the app's English whatever this Mac's language, as the words
    /// around it are.
    static func clock(_ left: Duration) -> String {
        let total = left.components.seconds
        func twoDigits(_ number: Int64) -> String { number < 10 ? "0\(number)" : "\(number)" }
        let seconds = twoDigits(total % 60)
        return total >= 3600 ? "\(total / 3600):\(twoDigits(total % 3600 / 60)):\(seconds)" : "\(total / 60):\(seconds)"
    }

    /// As VoiceOver says it: "Try again in 17 seconds", "Try again in 2 minutes, 5 seconds".
    static func spoken(_ left: Duration) -> String {
        let total = left.components.seconds
        let parts = [(total / 3600, "hour"), (total % 3600 / 60, "minute"), (total % 60, "second")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return "Try again in " + parts.joined(separator: ", ")
    }

    /// The start, then each moment the count of whole seconds left changes, a whole number of seconds before the end,
    /// and the end itself, so that a countdown says what `left` says and stops once it is over.
    struct Schedule: TimelineSchedule {
        let end: Date

        func entries(from startDate: Date, mode: TimelineScheduleMode) -> UnfoldFirstSequence<Date> {
            sequence(first: min(startDate, end)) { [end] date in
                // With n whole seconds left, rounded up, the count says n - 1 from n - 1 seconds before the end.
                date >= end ? nil
                    : end.addingTimeInterval(1 - min(end.timeIntervalSince(date), RetryCountdown.longest).rounded(.up))
            }
        }
    }
}

/// A capsule on the tray, in the toolbar's colours: the column's Extract Text and Try Again, and the bar's own. One that
/// can't be pressed is dimmed as the tray's round buttons are.
struct TrayCapsuleButtonStyle: ButtonStyle {
    var isOn = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, isOn: isOn)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let isOn: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: isOn ? ToolbarPalette.chosenFilterText : ToolbarPalette.glyph))
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Color(nsColor: fill), in: Capsule())
                .contentShape(Capsule())
                .opacity(isEnabled ? 1 : 0.4)
        }

        private var fill: NSColor {
            if configuration.isPressed { return ToolbarPalette.pressedFill }
            return isOn ? ToolbarPalette.chosenFilterFill : ToolbarPalette.foldedSearchFill
        }
    }
}

/// A round button on the tray, as the preview's close button: the bar's Copy and Save as Snippet.
struct TrayRoundButton: View {
    let symbol: String
    let label: String
    let help: String
    let identifier: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: ToolbarPalette.glyph))
                .frame(width: QuickAccessSearchControl.foldedWidth, height: QuickAccessSearchControl.foldedWidth)
                .background(Color(nsColor: ToolbarPalette.foldedSearchFill), in: Circle())
                .contentShape(Circle())
                .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .help(help)
    }
}

/// Segments on the tray, as the band's All | Snippets: Preview, then Text for an image and Translation for a text or an
/// image.
struct TraySegments: View {
    struct Segment: Identifiable {
        let id: String
        let title: String
        let isChosen: Bool
        var isEnabled = true
        /// The segment's help tag, with its key.
        var help: String?
        let action: () -> Void
    }

    let segments: [Segment]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(segments) { segment in
                Button(action: segment.action) {
                    Text(segment.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: segment.isChosen ? ToolbarPalette.chosenFilterText
                                                                        : ToolbarPalette.secondary))
                        .padding(.horizontal, 12)
                        .frame(height: 24)
                        .background {
                            if segment.isChosen {
                                Capsule().fill(Color(nsColor: ToolbarPalette.chosenSegmentFill))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!segment.isEnabled)
                .opacity(segment.isEnabled ? 1 : 0.5)
                .help(segment.help ?? "")
                .accessibilityAddTraits(segment.isChosen ? .isSelected : [])
                .accessibilityIdentifier("QuickAccessPreviewSegment.\(segment.id)")
            }
        }
        .padding(2)
        .background(Color(nsColor: ToolbarPalette.segmentsFill), in: Capsule())
    }
}

// MARK: Translation

/// The text a translation is of, as the column beside it shows it: still being read, the text, perhaps only its start,
/// the image whose text it is, or why it can't be shown.
enum TranslationOriginal: Equatable {
    case loading
    case text(String, isTruncated: Bool)
    /// The text is the one recognized in the image the preview shows.
    case image
    case unavailable(String)

    init(_ preview: PreviewContent?) {
        switch preview {
        case .text(let text, let isTruncated)?: self = .text(text, isTruncated: isTruncated)
        case .markdown(let document, let isTruncated)?: self = .text(document.source, isTruncated: isTruncated)
        case .failed(let refusal)?: self = .unavailable(refusal.message)
        case nil: self = .loading
        case .image?: self = .image
        case .url?, .files?, .info?: self = .unavailable(TranslationColumnWords.originalUnavailable)
        }
    }
}

/// A text clip with its translation beside it, on the card's tray, laid out as the text in an image is beside the
/// image: the text on the left in smaller, dimmer type, the translation on the right, with a thin line between them and
/// nothing of their own under either; for an image, the image on the left. Where the card is narrow, the translation
/// goes under the text.
struct QuickAccessTranslationSplit: View {
    let original: TranslationOriginal
    /// The preview of the clip translated: for an image, the image the column beside is the translation of.
    var preview: PreviewContent? = nil
    /// The app the text was copied from, when it is known.
    let applicationName: String?
    let column: TranslationColumn
    /// The language a translation is made in when the column shows none of its own.
    let target: Locale.Language
    /// The language to offer where the text is in the one asked for already.
    let nextTarget: Locale.Language?
    let ref: ContentRef
    /// Whether what the column shows is how the latest translation just ended.
    let isJustMade: Bool
    /// Whether answering a question the column shows keeps the answer.
    var keepsAnswer = true
    /// Where the column's translation is made, or was, or the text in its image is read first.
    let engine: ColumnEngine
    /// What VoiceOver calls the column by: where its translation is made, or was, or is to be.
    let titleEngine: ColumnEngine
    /// What the translation the column shows took, and about what that cost; nil for none to say.
    let usage: String?
    let onCommand: (QuickAccessCommand) -> Void
    /// Copies what the translation's own Copy takes: the selection, or all of it.
    let onCopy: (String) -> Void
    /// Where the translation's title is, in the band, as it is laid out: the language menu opens below it.
    var onLanguageTitleMoved: (CGRect) -> Void = { _ in }
    /// Whether a person may choose the engine that translates: the column's subtitle is then the menu of engines.
    var choosesEngine = false
    /// Where the column's subtitle is, in the band, as it is laid out: the engine menu opens below it.
    var onEngineSubtitleMoved: (CGRect) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether the translation has faded in beside the text: the one movement as the preview splits.
    @State private var showsTranslation = false

    var body: some View {
        GeometryReader { geometry in
            let sideBySide = geometry.size.width >= QuickAccessSplitPreview.sideBySideWidth
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                // An image stands beside the translation of its text, with the line passing over it while the text is
                // recognized; a text beside its own.
                if original == .image {
                    ImageColumn(preview: preview, applicationName: applicationName, isScanning: column.isScanningForText)
                } else {
                    OriginalColumn(text: original, applicationName: applicationName, onCommand: onCommand)
                }
                Group {
                    ColumnDivider(vertical: sideBySide)
                    TranslationColumnView(column: column, target: target, nextTarget: nextTarget,
                                          isJustMade: isJustMade, keepsAnswer: keepsAnswer, engine: engine,
                                          titleEngine: titleEngine, usage: usage, onCommand: onCommand,
                                          onCopy: onCopy,
                                          onLanguageTitleMoved: onLanguageTitleMoved, choosesEngine: choosesEngine,
                                          onEngineSubtitleMoved: onEngineSubtitleMoved)
                        .id(ref)
                }
                .opacity(showsTranslation || reduceMotion ? 1 : 0)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showsTranslation = true }
        }
    }
}

/// The text being translated: under the card's title type, in 14 pt and the secondary colour, so the translation
/// stands out beside it.
private struct OriginalColumn: View {
    let text: TranslationOriginal
    let applicationName: String?
    let onCommand: (QuickAccessCommand) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(TranslationColumnWords.original).font(.system(size: 12, weight: .bold))
            Text(applicationName.map { "From \($0)" } ?? " ").font(.system(size: 11)).foregroundStyle(.secondary)
                .accessibilityHidden(applicationName == nil)
            Group {
                switch text {
                case .text(let text, let isTruncated):
                    // The preview's own text, so selecting part of it and copying it works as it does there.
                    VStack(alignment: .leading, spacing: 8) {
                        PreviewText(text: text, accessibilityName: TranslationColumnWords.original,
                                    accessibilityID: "QuickAccessTranslationOriginal",
                                    font: .systemFont(ofSize: 14), textColor: .secondaryLabelColor,
                                    textInset: .zero, onCommand: onCommand)
                        if isTruncated {
                            Text(TranslationColumnWords.originalTruncated)
                                .font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                    }
                case .image:
                    // The split shows the image itself in this column's place.
                    EmptyView()
                case .unavailable(let message):
                    Text(message).font(.system(size: 14)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                case .loading:
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.top, 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TranslationColumnWords.original)
    }
}

/// The translation under its language and how it was made, or what stands for it: an offer to translate, the
/// translation under way, or why there is none. One display shows the translation from the moment it starts until it
/// is made, so it is typed out as it comes; one kept from before, or brought back by stopping a translation, shows at
/// once. Why a translation left no new text, the panel says as it ends (`ResultColumnEndings`).
struct TranslationColumnView<Accessory: View>: View {
    /// What the column, its Translate and its language menu are called to assistive apps and UI tests, and what the
    /// names of its question's controls begin with.
    struct Identifiers {
        let column: String
        let translate: String
        let language: String
        var question = "QuickAccess"
        var engine = "QuickAccessTranslationEngine"
    }

    /// What the language's name says it does, with its key where it has one.
    let languageMenuHelp: String

    let column: TranslationColumn
    let target: Locale.Language
    let nextTarget: Locale.Language?
    let isJustMade: Bool
    /// Whether answering a question the column shows keeps the answer.
    let keepsAnswer: Bool
    /// Where the column's translation is made, or was, or the text in its image is read first: what its subtitle names.
    let engine: ColumnEngine
    /// What VoiceOver calls the column by: where its translation is made, or was, or is to be. While the text in an
    /// image is read first, the engine that is to translate it.
    let titleEngine: ColumnEngine
    /// What the translation the column shows took, and about what that cost; nil for none to say.
    let usage: String?
    let identifiers: Identifiers
    let onCommand: (QuickAccessCommand) -> Void
    let onCopy: (String) -> Void
    let onLanguageTitleMoved: (CGRect) -> Void
    /// Takes a key pressed in the column's text before the text does: true when it took it.
    let onKeyDown: @MainActor (NSEvent) -> Bool
    /// Whether a person may choose the engine that translates: the subtitle is then the menu of engines.
    let choosesEngine: Bool
    /// Where the subtitle is, as it is laid out, while it is the menu of engines: the menu opens below it.
    let onEngineSubtitleMoved: (CGRect) -> Void
    /// The key that answers the column's question as its default button does.
    let questionKey: SendQuestionView.DefaultKey
    /// What stands at the end of the column's title.
    let accessory: Accessory
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(column: TranslationColumn, target: Locale.Language, nextTarget: Locale.Language?, isJustMade: Bool,
         keepsAnswer: Bool = true, engine: ColumnEngine, titleEngine: ColumnEngine, usage: String?,
         identifiers: Identifiers,
         onCommand: @escaping (QuickAccessCommand) -> Void,
         onCopy: @escaping (String) -> Void, onLanguageTitleMoved: @escaping (CGRect) -> Void,
         languageMenuHelp: String = TranslationColumnWords.languageMenuHelp,
         onKeyDown: @escaping @MainActor (NSEvent) -> Bool, questionKey: SendQuestionView.DefaultKey = .returnKey,
         choosesEngine: Bool = false, onEngineSubtitleMoved: @escaping (CGRect) -> Void = { _ in },
         @ViewBuilder accessory: () -> Accessory) {
        self.column = column
        self.target = target
        self.nextTarget = nextTarget
        self.isJustMade = isJustMade
        self.keepsAnswer = keepsAnswer
        self.engine = engine
        self.titleEngine = titleEngine
        self.usage = usage
        self.identifiers = identifiers
        self.languageMenuHelp = languageMenuHelp
        self.onCommand = onCommand
        self.onCopy = onCopy
        self.onLanguageTitleMoved = onLanguageTitleMoved
        self.onKeyDown = onKeyDown
        self.questionKey = questionKey
        self.choosesEngine = choosesEngine
        self.onEngineSubtitleMoved = onEngineSubtitleMoved
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    languageTitle
                    ColumnSubtitle(text: TranslationColumnWords.subtitle(for: column, engine: engine, usage: usage),
                                   choosesEngine: choosesEngine && column.namesItsEngine,
                                   help: TranslationColumnWords.engineMenuHelp,
                                   hint: TranslationColumnWords.engineMenuHint, identifier: identifiers.engine,
                                   onChoose: { onCommand(.chooseEngine) }, onMoved: onEngineSubtitleMoved)
                }
                Spacer(minLength: 0)
                accessory
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // While the translation runs, a thin line moves along under the column's title, as on the clip's card. While an
        // image's text is recognized first, the line passing over the image is the one that moves.
        .overlay(alignment: .top) {
            if case .translating = column {
                StripProgressLine(color: .accentColor, isDark: colorScheme == .dark,
                                  increasedContrast: contrast == .increased)
                    .frame(height: 2)
                    .padding(.horizontal, 24)
                    .padding(.top, 44)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TranslationColumnWords.spokenTitle(engine: titleEngine))
        .accessibilityIdentifier(identifiers.column)
    }

    /// The language the column's translation is in, or is to be in.
    private var language: Locale.Language {
        column.language.map(Locale.Language.init(identifier:)) ?? target
    }

    /// The language's name is the menu of languages to translate into, as ⌥⌘T is: "Chinese (Simplified) ⌄".
    private var languageTitle: some View {
        Button { onCommand(.chooseTranslationLanguage) } label: {
            HStack(spacing: 3) {
                Text(language.displayName).font(.system(size: 12, weight: .bold))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(languageMenuHelp)
        .accessibilityLabel(language.displayName)
        .accessibilityHint(TranslationColumnWords.languageMenuHint)
        .accessibilityIdentifier(identifiers.language)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onLanguageTitleMoved($0) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            note
            if let shown {
                StreamingTextView(text: shown.text, mode: shown.mode,
                                  announcements: .init(start: "Translating", finish: "Translated"),
                                  allowsCopyingAll: shown.mode != .writing && shown.isWhole,
                                  onCopy: { [onCopy] in onCopy($0) },
                                  onKeyDown: onKeyDown)
            }
            switch column {
            case .loading:
                ProgressView().controlSize(.small)
            case .notStarted:
                Button { onCommand(.translate(into: nil)) } label: {
                    HStack(spacing: 8) {
                        Text(TranslationColumnWords.translate(into: target))
                        ReviewKeycap(symbol: "⌘T")
                    }
                }
                .buttonStyle(TrayCapsuleButtonStyle())
                .accessibilityLabel(TranslationColumnWords.translate(into: target))
                .accessibilityIdentifier(identifiers.translate)
                .help("\(TranslationColumnWords.translate(into: target)) (⌘T)")
            case .asking(let question):
                SendQuestionView(question: question, keepsAnswer: keepsAnswer, identifierPrefix: identifiers.question,
                                 onCommand: onCommand, defaultKey: questionKey)
            case .nothingToTranslate, .failedAgain(.nothingToTranslate, _, _):
                Text(TranslationColumnWords.nothingToTranslate).font(.system(size: 14)).foregroundStyle(.secondary)
            case .noTextInImage, .failedAgain(.noTextInImage, _, _):
                Text(TextColumnWords.noText).font(.system(size: 14)).foregroundStyle(.secondary)
            case .failed(let error, _):
                Text(error.shownMessage).font(.system(size: 14)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if error.kind == .alreadyInTargetLanguage, let nextTarget {
                    Button(TranslationColumnWords.translate(into: nextTarget)) {
                        onCommand(.translate(into: nextTarget.translationCode))
                    }
                    .buttonStyle(TrayCapsuleButtonStyle())
                } else {
                    HStack(spacing: 8) {
                        tryAgain(notBefore: error.notBefore)
                        if let action = FailureAction(error) {
                            FailureActionButton(action: action, onCommand: onCommand)
                        }
                    }
                }
            case .translating, .recognizingText, .translation, .unsaved, .failedAgain:
                EmptyView()
            }
        }
    }

    /// What became of the translation shown, above it, where it is read first: translating again failed and left it,
    /// it stopped part of the way, or the library couldn't keep it.
    @ViewBuilder
    private var note: some View {
        switch column {
        case .failedAgain(let kept, let error, let asked):
            noteLine(TranslationColumnWords.failedAgain(leaving: kept, because: error, asked: asked),
                     help: error.shownMessage, offersTryAgain: true, notBefore: error.notBefore,
                     action: FailureAction(error))
        case .translation(_, _, .stopped), .translation(_, _, .truncated), .unsaved(_, _, .stopped),
             .unsaved(_, _, .truncated):
            noteLine(TranslationColumnWords.stopped, help: nil, offersTryAgain: true)
        case .unsaved:
            noteLine(TranslationColumnWords.notSaved, help: nil, offersTryAgain: false)
        case .loading, .notStarted, .asking, .translating, .recognizingText, .translation, .nothingToTranslate,
             .noTextInImage, .failed:
            EmptyView()
        }
    }

    /// A line above the translation, with Try Again where it offers that, once it may help, and what sets right a
    /// failure where there is such a thing.
    private func noteLine(_ words: String, help: String?, offersTryAgain: Bool, notBefore: Date? = nil,
                          action: FailureAction? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            let line = Text(words)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let help { line.help(help) } else { line }
            if offersTryAgain { tryAgain(notBefore: notBefore) }
            if let action { FailureActionButton(action: action, onCommand: onCommand) }
        }
    }

    private func tryAgain(notBefore: Date?) -> some View {
        TryAgainButton(title: TranslationColumnWords.tryAgain, help: "\(TranslationColumnWords.tryAgain) (⌘T)",
                       notBefore: notBefore) { onCommand(.translate(into: nil)) }
    }

    /// The translation the display shows, how: typed out while it is made, then finished, or at once, and whether it is
    /// whole, so that copying it all, with nothing selected, takes it. Part of one is copied by selecting it.
    private var shown: (text: String, mode: StreamingTextDisplay.Mode, isWhole: Bool)? {
        switch column {
        case .translating(let snapshot, _):
            let mode = StreamingTextDisplay.Mode(snapshot.phase)
            return (snapshot.text(), mode == .finishing && !snapshot.hasText ? .still : mode,
                    snapshot.phase == .finished(.completed))
        case .translation(let text, _, let status):
            return (text, isJustMade && status == .complete ? .finishing : .still, status == .complete)
        case .unsaved(let text, _, let status):
            return (text, isJustMade && status == .complete ? .finishing : .still, status == .complete)
        // What a failed translation left, as it was: not typed out again.
        case .failedAgain(.translation(let text, _, let status), _, _),
             .failedAgain(.unsaved(let text, _, let status), _, _):
            return (text, .still, status == .complete)
        case .loading, .notStarted, .asking, .recognizingText, .nothingToTranslate, .noTextInImage, .failed,
             .failedAgain:
            return nil
        }
    }
}

/// The translation column's own words, as the column and its subtitle say them.
enum TranslationColumnWords {
    static let title = "Translation"
    static let original = "Original"
    static let tryAgain = "Try Again"
    static let stopped = "Stopped. This translation is incomplete."
    /// What VoiceOver hears as the text in an image is recognized before it is translated.
    static let recognizingFirst = "Recognizing the text in the image first"
    static let notSaved = "The translation couldn't be saved."
    static let nothingToTranslate = "Nothing in this text to translate."
    static let originalUnavailable = "This text can't be shown here."
    static let originalTruncated = "Only the start of this text is shown here."
    /// The help, and what VoiceOver hears, of the language's name above the translation, which is its menu.
    static let languageMenuHelp = "Translate into another language (⌥⌘T)"
    static let languageMenuHint = "Chooses the language to translate into."
    /// What the subtitle does where it is the menu of engines.
    static let engineMenuHelp = "Translate with another engine"
    static let engineMenuHint = "Chooses the engine to translate with."

    /// "Translate to Chinese (Simplified)".
    static func translate(into language: Locale.Language) -> String {
        "Translate to \(language.displayName)"
    }

    /// The column's subtitle, which names `engine`: the one translating, or that translated, or, while the text in an
    /// image is read first, the one reading it.
    static func subtitle(for column: TranslationColumn, engine: ColumnEngine) -> String {
        switch column {
        case .translating(let snapshot, _) where snapshot.phase == .queued: "Waiting to translate \(engine.phrase)…"
        // Sent, a request waits for the provider to take it.
        case .translating(let snapshot, _) where snapshot.phase == .waiting && snapshot.info == nil:
            engine.sending ?? "Translating \(engine.phrase)…"
        case .translating: "Translating \(engine.phrase)…"
        case .recognizingText(_, false): "Waiting to recognize the text first \(engine.phrase)…"
        case .recognizingText: "Recognizing the text first \(engine.phrase)…"
        case .translation(_, _, .complete), .unsaved(_, _, .complete): "Translated \(engine.phrase)"
        case .translation, .unsaved: "Stopped \(engine.phrase)"
        case .failedAgain(let kept, _, _): subtitle(for: kept, engine: engine)
        case .asking: QuestionWords.notSent
        // Until the column has read what the store kept, it can't say what made what it will show.
        case .loading: ""
        case .notStarted, .nothingToTranslate, .noTextInImage, .failed: engine.title
        }
    }

    /// The subtitle, with what the translation it shows took after it, where there is `usage` to say.
    static func subtitle(for column: TranslationColumn, engine: ColumnEngine, usage: String?) -> String {
        let words = subtitle(for: column, engine: engine)
        return usage.map { "\(words), \($0)" } ?? words
    }

    /// What the column is called to VoiceOver, with where its translation is made: "Translation, on this Mac".
    static func spokenTitle(engine: ColumnEngine) -> String { "\(title), \(engine.phrase)" }

    /// What the column says as translating again comes to nothing and leaves what it had: "Couldn't translate to
    /// Japanese. The Chinese (Simplified) translation is unchanged.", or, where the clip became unavailable meanwhile,
    /// that.
    static func failedAgain(leaving kept: TranslationColumn, because error: GenerationError, asked: String?) -> String {
        let what: String
        if error.kind == .contentUnavailable {
            what = error.message
        } else if let asked {
            what = "Couldn't translate to \(Locale.Language(identifier: asked).displayName)."
        } else {
            what = "Couldn't translate this text again."
        }
        // Only a translation that stays is named: there is none where nothing was found to translate.
        switch kept {
        case .translation(_, let language?, _), .unsaved(_, let language?, _):
            return what + " The \(Locale.Language(identifier: language).displayName) translation is unchanged."
        case .loading, .notStarted, .asking, .translating, .recognizingText, .translation, .unsaved,
             .nothingToTranslate, .noTextInImage, .failed, .failedAgain:
            return what
        }
    }
}

extension TranslationColumn {
    /// What VoiceOver hears of the column as a translation ends here without new text; nil where the translation speaks
    /// for itself.
    var endingWords: String? {
        switch self {
        case .nothingToTranslate: TranslationColumnWords.nothingToTranslate
        case .noTextInImage: TextColumnWords.noText
        case .failed(let error, _): error.message
        case .failedAgain(let kept, let error, let asked):
            TranslationColumnWords.failedAgain(leaving: kept, because: error, asked: asked)
        case .translation(_, _, .stopped), .translation(_, _, .truncated), .unsaved(_, _, .stopped),
             .unsaved(_, _, .truncated): TranslationColumnWords.stopped
        case .loading, .notStarted, .asking, .translating, .recognizingText, .translation, .unsaved: nil
        }
    }

    /// Whether the column has read what it needs to show.
    var isRead: Bool { self != .loading }

    /// Whether the subtitle names the engine that makes, or made, the translation, and so can be its menu: not while
    /// the column reads what was kept, asks before sending, or reads an image's text first, when it names the reader.
    var namesItsEngine: Bool {
        switch self {
        case .loading, .asking, .recognizingText: false
        case .notStarted, .translating, .translation, .unsaved, .nothingToTranslate, .noTextInImage, .failed,
             .failedAgain: true
        }
    }
}
