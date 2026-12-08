import AppKit
import XCTest
@testable import Keeptide

@MainActor
final class StreamingTextDisplayTests: XCTestCase {
    private var time = 0.0
    private var announced: [String] = []
    private let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")

    private func makeDisplay() -> StreamingTextDisplay {
        let display = StreamingTextDisplay(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
        display.now = { [unowned self] in time }
        display.isOnScreen = { _ in true }
        display.reducesMotion = { false }
        display.postAnnouncement = { [unowned self] _, message in announced.append(message) }
        return display
    }

    func testTheLineUnderThePointerIsTheOneLaidOutThere() throws {
        let display = makeDisplay()
        display.update(text: "First line\nSecond line", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)

        XCTAssertEqual(textView.line(at: point(in: frames[0], of: textView)), PointedLine(text: "First line", occurrence: 0))
        XCTAssertEqual(textView.line(at: point(in: frames[1], of: textView)), PointedLine(text: "Second line", occurrence: 0))
        let below = NSPoint(x: 10, y: frames[1].maxY + textView.textContainerOrigin.y + 40)
        XCTAssertNil(textView.line(at: below), "Below the text")
    }

    func testMovingOverTheTextSaysEachLineOnceAndLeavingSaysNone() throws {
        let display = makeDisplay()
        var said: [String?] = []
        display.onHoverLine = { said.append($0?.text) }
        display.update(text: "First line\nSecond line", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)

        textView.mouseMoved(with: try mouseMoved(to: point(in: frames[0], of: textView), in: textView))
        // SwiftUI hands the text a new listener with each update: the line it is over isn't said again.
        display.onHoverLine = { said.append($0?.text) }
        for frame in [frames[0], frames[1]] {
            textView.mouseMoved(with: try mouseMoved(to: point(in: frame, of: textView), in: textView))
        }
        textView.mouseExited(with: try mouseExited(textView))

        XCTAssertEqual(said, ["First line", "Second line", nil])
    }

    func testTheTextFollowsThePointerOnlyWhileSomeoneListens() throws {
        let display = makeDisplay()
        display.update(text: "First line\nSecond line", mode: .still)
        let (textView, _) = try laidOutLines(in: display)
        let before = textView.trackingAreas.count

        display.onHoverLine = { _ in }
        XCTAssertEqual(textView.trackingAreas.count, before + 1)
        display.onHoverLine = { _ in }
        XCTAssertEqual(textView.trackingAreas.count, before + 1, "Listening again adds nothing")

        display.onHoverLine = nil
        XCTAssertEqual(textView.trackingAreas.count, before)
    }

    func testALineIsFoundOnceTheTextIsLaidOutTheOlderWay() throws {
        let display = makeDisplay()
        display.update(text: "First line\nSecond line", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)
        let second = point(in: frames[1], of: textView)

        // Asking for the older layout manager makes the text view fall back to it.
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        layoutManager.ensureLayout(for: try XCTUnwrap(textView.textContainer))
        XCTAssertNil(textView.textLayoutManager)

        XCTAssertEqual(textView.line(at: second), PointedLine(text: "Second line", occurrence: 0))
        let below = NSPoint(x: 10, y: frames[1].maxY + textView.textContainerOrigin.y + 40)
        XCTAssertNil(textView.line(at: below))
    }

    func testARepeatedLineSaysWhichOfThemItIs() throws {
        let display = makeDisplay()
        display.update(text: "Total\nYes\nNote\nYes", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)

        XCTAssertEqual(textView.line(at: point(in: frames[1], of: textView)), PointedLine(text: "Yes", occurrence: 0))
        XCTAssertEqual(textView.line(at: point(in: frames[3], of: textView)), PointedLine(text: "Yes", occurrence: 1))
    }

    func testALineScrolledUnderAStillPointerIsSaid() async throws {
        let display = makeDisplay()
        display.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        display.update(text: (1...40).map { "Line \($0)" }.joined(separator: "\n"), mode: .still)
        let (textView, frames) = try laidOutLines(in: display)
        var said: [String?] = []
        display.onHoverLine = { said.append($0?.text) }
        let pointer = textView.convert(point(in: frames[0], of: textView), to: nil)
        textView.pointerLocation = { _ in pointer }
        textView.isKeyWindow = { _ in true }
        let clip = try XCTUnwrap(textView.enclosingScrollView?.contentView)

        clip.scroll(to: NSPoint(x: 0, y: frames[10].minY))
        textView.enclosingScrollView?.reflectScrolledClipView(clip)

        let under = textView.line(at: textView.convert(pointer, from: nil))?.text
        XCTAssertNotNil(under)
        XCTAssertNotEqual(under, "Line 1")
        await waitUntil("the line is said") { said.last == under }

        // Outside what the text shows, no line is under the pointer, though one is laid out there.
        textView.pointerLocation = { _ in textView.convert(NSPoint(x: 10, y: textView.visibleRect.maxY + 30), to: nil) }
        textView.refreshHover()
        await waitUntil("none is said") { said.last == .some(nil) }
    }

    func testNewTextUnderAStillPointerIsSaid() async throws {
        let display = makeDisplay()
        display.update(text: "First line\nSecond line", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)
        var said: [String?] = []
        display.onHoverLine = { said.append($0?.text) }
        let pointer = textView.convert(point(in: frames[0], of: textView), to: nil)
        textView.pointerLocation = { _ in pointer }
        textView.isKeyWindow = { _ in true }

        // As when Try Again reads the image again, twice before the listener is told.
        display.update(text: "Another first line\nAnother second line", mode: .still)
        display.update(text: "Other first line\nOther second line", mode: .still)
        XCTAssertEqual(said, [], "Not while the display is updated, as SwiftUI updates it")

        await waitUntil("the line is said") { !said.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(said, ["Other first line"], "The latest line only")
    }

    func testALineIsCountedAgainAmongTheSameOnceTheTextAboveItIsReplaced() throws {
        let display = makeDisplay()
        display.update(text: "Yes\nYes", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)
        let second = point(in: frames[1], of: textView)
        XCTAssertEqual(textView.line(at: second), PointedLine(text: "Yes", occurrence: 1))

        // The same length above it, so the line starts where it did, and says the same.
        display.update(text: "Noo\nYes", mode: .still)
        let layout = try XCTUnwrap(textView.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)

        XCTAssertEqual(textView.line(at: second), PointedLine(text: "Yes", occurrence: 0))
    }

    func testTheWindowGoingToTheBackSaysNothingIsUnderThePointer() async throws {
        let display = makeDisplay()
        var said: [String?] = []
        display.onHoverLine = { said.append($0?.text) }
        display.update(text: "First line\nSecond line", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)
        let window = try XCTUnwrap(textView.window)
        textView.mouseMoved(with: try mouseMoved(to: point(in: frames[0], of: textView), in: textView))

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(said, ["First line", nil])
        // While the window isn't key, no line is under the pointer.
        let first = textView.convert(point(in: frames[0], of: textView), to: nil)
        textView.pointerLocation = { _ in first }
        textView.refreshHover()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(said, ["First line", nil])

        let pointer = textView.convert(point(in: frames[1], of: textView), to: nil)
        textView.pointerLocation = { _ in pointer }
        textView.isKeyWindow = { _ in true }
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await waitUntil("the line is said") { said.count == 3 }
        XCTAssertEqual(said, ["First line", nil, "Second line"])
    }

    func testTheTextGoingAwaySaysNothingIsUnderThePointer() async throws {
        let display = makeDisplay()
        var said: [String?] = []
        display.onHoverLine = { said.append($0?.text) }
        display.update(text: "First line\nSecond line", mode: .still)
        let (textView, frames) = try laidOutLines(in: display)
        textView.mouseMoved(with: try mouseMoved(to: point(in: frames[0], of: textView), in: textView))

        // As when a failure takes the column's text away.
        display.removeFromSuperview()

        await waitUntil("it is said") { said.count == 2 }
        XCTAssertEqual(said, ["First line", nil])
    }

    // MARK: Lines under the pointer

    /// The display in a window, laid out, and the frames of its lines in the text container.
    private func laidOutLines(in display: StreamingTextDisplay) throws -> (GeneratedTextView, [CGRect]) {
        let window = NSWindow(contentRect: display.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        window.contentView?.addSubview(display)
        display.layoutSubtreeIfNeeded()
        let textView = display.textView
        let layout = try XCTUnwrap(textView.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        var frames: [CGRect] = []
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) {
            frames.append($0.layoutFragmentFrame)
            return true
        }
        XCTAssertGreaterThanOrEqual(frames.count, 2)
        return (textView, frames)
    }

    /// A point in the text view, inside a line's frame.
    private func point(in frame: CGRect, of textView: NSTextView) -> NSPoint {
        NSPoint(x: frame.minX + 4 + textView.textContainerOrigin.x, y: frame.midY + textView.textContainerOrigin.y)
    }

    private func mouseMoved(to point: NSPoint, in view: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(point, to: nil), modifierFlags: [],
                                         timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                         eventNumber: 0, clickCount: 0, pressure: 0))
    }

    private func mouseExited(_ view: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                             eventNumber: 0, trackingNumber: 0, userData: nil))
    }

    func testTextAlreadyThereShowsAtOnce() {
        let display = makeDisplay()
        display.update(text: "Already here", mode: .writing)
        XCTAssertEqual(display.shownText, "Already here")
    }

    func testTextThatArrivesLaterIsTypedOutByAppending() {
        let display = makeDisplay()
        display.update(text: "", mode: .writing)
        display.update(text: "Hello, world. This arrives in one burst.", mode: .writing)
        XCTAssertEqual(display.shownText, "")
        display.tick(at: 0.05)
        XCTAssertFalse(display.shownText.isEmpty)
        XCTAssertLessThan(display.shownText.count, 40)
        var previous = display.shownText
        for frame in 4...30 {
            display.tick(at: Double(frame) / 60)
            XCTAssertTrue(display.shownText.hasPrefix(previous), "text is only ever added")
            previous = display.shownText
        }
        XCTAssertEqual(display.shownText, "Hello, world. This arrives in one burst.")
    }

    func testTextGrowingInRandomPiecesIsShownWholeCharacterByCharacter() {
        let display = makeDisplay()
        let text = "Team 👩‍💻 cafe\u{301} 🇺🇸 done. 季度报告周五截止。Ready 👍🏽!"
        let scalars = Array(text.unicodeScalars)
        let boundaries = Set(text.indices.map { $0.utf16Offset(in: text) } + [text.utf16.count])
        var random = SeededRandom(seed: 7)
        var received = 0
        display.update(text: "", mode: .writing)
        var frame = 0
        while received < scalars.count || display.shownText != text {
            if received < scalars.count {
                received = min(scalars.count, received + Int(random.next() % 4) + 1)
                var piece = String.UnicodeScalarView()
                piece.append(contentsOf: scalars[..<received])
                time = Double(frame) / 120
                display.update(text: String(piece), mode: .writing)
            }
            frame += 1
            display.tick(at: Double(frame) / 120)
            let shown = display.shownText
            XCTAssertTrue(text.utf16.starts(with: shown.utf16), "only a prefix of the text is shown")
            if received == scalars.count {
                XCTAssertTrue(boundaries.contains(shown.utf16.count), "“\(shown)” ends inside a character")
            }
            if frame > 2_000 { return XCTFail("the display never caught up") }
        }
    }

    func testACharacterCompletedByTheNextDeltaIsShownWhole() {
        let display = makeDisplay()
        display.update(text: "", mode: .writing)
        display.update(text: "Team 👩", mode: .writing)
        display.tick(at: 1)
        XCTAssertEqual(display.shownText, "Team 👩")
        time = 2
        display.update(text: "Team 👩\u{200D}💻 done", mode: .writing)
        display.tick(at: 3)
        XCTAssertEqual(display.shownText, "Team 👩‍💻 done")
    }

    func testTheSelectionStaysPutWhileTextIsAppended() {
        let display = makeDisplay()
        display.update(text: "", mode: .writing)
        display.update(text: "First part", mode: .writing)
        display.tick(at: 1)
        display.textView.setSelectedRange(NSRange(location: 6, length: 4))
        time = 2
        display.update(text: "First part, and a second part", mode: .writing)
        display.tick(at: 2.1)
        display.tick(at: 3)
        XCTAssertEqual(display.shownText, "First part, and a second part")
        XCTAssertEqual(display.textView.selectedRange(), NSRange(location: 6, length: 4), "even touching the old end")
    }

    func testTextThatChangesOtherThanByGrowingShowsAtOnce() {
        let display = makeDisplay()
        display.update(text: "", mode: .writing)
        display.update(text: "Draft that is", mode: .writing)
        display.update(text: "Rewritten", mode: .writing)
        XCTAssertEqual(display.shownText, "Rewritten")
    }

    func testStoppingShowsEverythingReceived() {
        let display = makeDisplay()
        display.update(text: "", mode: .writing)
        let text = "A sentence that is still being typed when the person stops"
        display.update(text: text, mode: .writing)
        display.tick(at: 0.05)
        XCTAssertNotEqual(display.shownText, text)
        display.update(text: text, mode: .still)
        XCTAssertEqual(display.shownText, text)
    }

    func testReduceMotionShowsTextAsItArrives() {
        let display = makeDisplay()
        display.reducesMotion = { true }
        display.update(text: "", mode: .writing)
        display.update(text: "A whole chunk", mode: .writing)
        XCTAssertEqual(display.shownText, "A whole chunk")
    }

    func testADisplayOffScreenDoesNotType() {
        let display = makeDisplay()
        display.isOnScreen = { _ in false }
        display.update(text: "", mode: .writing)
        display.update(text: "Arrived while hidden", mode: .writing)
        XCTAssertEqual(display.shownText, "Arrived while hidden")
    }

    func testCopyGoesToTheHandlerAndIsOffWithoutOne() {
        let display = makeDisplay()
        display.update(text: "Copy me", mode: .still)
        XCTAssertFalse(display.textView.validateMenuItem(copyItem), "no handler, no Copy")

        var copied: [String] = []
        display.onCopy = { copied.append($0) }
        display.textView.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertTrue(display.textView.validateMenuItem(copyItem))
        display.textView.copy(nil)
        XCTAssertEqual(copied, ["Copy"])
    }

    func testCopyingEverythingNeedsAWholeResult() {
        let display = makeDisplay()
        var copied: [String] = []
        display.onCopy = { copied.append($0) }
        display.update(text: "A stopped translation", mode: .still)
        display.textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(display.textView.validateMenuItem(copyItem), "part of a result can only be copied by selecting")

        display.allowsCopyingAll = true
        XCTAssertTrue(display.textView.validateMenuItem(copyItem))
        XCTAssertTrue(display.textView.validateUserInterfaceItem(copyItem))
        display.textView.copy(nil)
        XCTAssertEqual(copied, ["A stopped translation"])
    }

    func testCopyingEverythingWhileItIsTypedOutTakesTheWholeText() {
        let display = makeDisplay()
        var copied: [String] = []
        display.onCopy = { copied.append($0) }
        display.allowsCopyingAll = true
        display.update(text: "", mode: .writing)
        display.update(text: "Hello, world. This arrives in one burst.", mode: .finishing)
        display.tick(at: 0.05)
        XCTAssertLessThan(display.shownText.count, 40, "Still being typed out")

        display.textView.copy(nil)

        XCTAssertEqual(copied, ["Hello, world. This arrives in one burst."])
    }

    func testCopyTakesEverySelectedRange() {
        let display = makeDisplay()
        var copied: [String] = []
        display.onCopy = { copied.append($0) }
        display.update(text: "one two three", mode: .still)
        display.textView.selectedRanges = [
            NSValue(range: NSRange(location: 0, length: 3)), NSValue(range: NSRange(location: 8, length: 5)),
        ]
        display.textView.copy(nil)
        XCTAssertEqual(copied, ["one\nthree"])
    }

    func testTheCaretShowsOnlyWhileWriting() {
        let display = makeDisplay()
        display.update(text: "", mode: .writing)
        XCTAssertTrue(display.isCaretVisible)
        display.update(text: "Finished text", mode: .finishing)
        XCTAssertTrue(display.isCaretVisible, "the rest is still being typed")
        display.tick(at: 1)
        XCTAssertFalse(display.isCaretVisible)
        display.update(text: "Finished text", mode: .still)
        XCTAssertFalse(display.isCaretVisible)
    }

    func testVoiceOverHearsWhenWritingStartsAndEnds() {
        let display = makeDisplay()
        display.announcements = .init(start: "Translating with Claude Haiku 5.5", finish: "Translation ready")
        display.update(text: "", mode: .still)
        XCTAssertEqual(announced, [], "a queued job hasn't started")
        display.update(text: "", mode: .writing)
        display.update(text: "Some", mode: .writing)
        display.update(text: "Some text", mode: .writing)
        XCTAssertEqual(announced, ["Translating with Claude Haiku 5.5"])
        display.update(text: "Some text", mode: .finishing)
        XCTAssertEqual(announced, ["Translating with Claude Haiku 5.5", "Translation ready"])
    }

    func testOnlyAWholeResultAnnouncesItsEndAndCanBeCopiedWhole() {
        let announcements = StreamingTextDisplay.Announcements(start: "Translating", finish: "Translation ready")
        let cutOff = StreamingTextView(
            snapshot: GenerationSnapshot(phase: .finished(.truncated), texts: [.main: "Cut"]),
            announcements: announcements)
        XCTAssertNil(cutOff.announcements.finish)
        XCTAssertFalse(cutOff.allowsCopyingAll)
        let whole = StreamingTextView(
            snapshot: GenerationSnapshot(phase: .finished(.completed), texts: [.main: "Done"]),
            announcements: announcements)
        XCTAssertEqual(whole.announcements.finish, "Translation ready")
        XCTAssertTrue(whole.allowsCopyingAll)
        XCTAssertEqual(whole.mode, .finishing)
    }
}

/// A small deterministic generator, so a failing random case can be replayed.
private struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }
}
