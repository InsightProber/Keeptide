import AppKit
import VisionKit
import XCTest
@testable import Keeptide

/// Live Text over an image in the library: what is selected in it is copied through Keeptide, never by VisionKit
/// itself. No test here sends a key or chooses a menu item where VisionKit could take it, since VisionKit would write
/// the general pasteboard: the window's and the Edit menu's tests use a stand-in for the image, and the image menu's
/// test sends its Copy to the image's view only.
@MainActor
final class LiveTextImageTests: XCTestCase {
    // MARK: The library window's ⌘C

    func testCommandCWithTextSelectedInAnImageCopiesItThroughKeeptide() throws {
        let (window, source) = makeWindow()

        XCTAssertTrue(window.performKeyEquivalent(with: try key("c", in: window)))

        XCTAssertEqual(source.asked, 1)
    }

    func testCommandCInAnImageWithNothingSelectedGoesNoFurther() throws {
        let (window, source) = makeWindow()
        source.canCopyLiveTextSelection = false

        XCTAssertTrue(window.performKeyEquivalent(with: try key("c", in: window)),
                      "The menu bar's Copy would send it to VisionKit")

        XCTAssertEqual(source.asked, 1, "The image beeps, with nothing selected")
    }

    func testOnlyCommandCIsTaken() throws {
        let (window, source) = makeWindow()
        for (characters, modifiers) in [("C", [.command, .shift]), ("c", [.command, .option]), ("v", .command),
                                        ("c", [.command, .control])] as [(String, NSEvent.ModifierFlags)] {
            XCTAssertFalse(window.performKeyEquivalent(with: try key(characters, modifiers, in: window)),
                           "\(characters) with \(modifiers.rawValue)")
        }
        XCTAssertEqual(source.asked, 0)

        // Caps Lock is no modifier a shortcut asks for.
        XCTAssertTrue(window.performKeyEquivalent(with: try key("c", [.command, .capsLock], in: window)))
        XCTAssertEqual(source.asked, 1)
    }

    func testCommandCIsKnownByWhatTheKeyTypesWithCommand() throws {
        let (window, source) = makeWindow()
        // On a layout such as Russian, the C key types "с" alone and "c" with ⌘, which is how the menu bar knows it.
        let event = try key("с", in: window)
        try XCTSkipUnless(event.characters(byApplyingModifiers: .command) == "c",
                          "This Mac's keyboard layout puts another letter on the C key with ⌘")

        XCTAssertTrue(window.performKeyEquivalent(with: event))

        XCTAssertEqual(source.asked, 1)
    }

    func testAHeldCommandCCopiesOnce() throws {
        let (window, source) = makeWindow()

        XCTAssertTrue(window.performKeyEquivalent(with: try key("c", in: window)))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("c", isRepeat: true, in: window)),
                      "Its repeats go no further either")

        XCTAssertEqual(source.asked, 1)
    }

    func testCommandCOutsideAnImageIsNotTaken() throws {
        let (window, source) = makeWindow()
        let elsewhere = FocusableView()
        window.contentView?.addSubview(elsewhere)
        XCTAssertTrue(window.makeFirstResponder(elsewhere))

        XCTAssertFalse(window.performKeyEquivalent(with: try key("c", in: window)))

        XCTAssertEqual(source.asked, 0)
    }

    func testCommandCForAnotherWindowIsNotTaken() throws {
        let (window, source) = makeWindow()
        let panel = makePlainWindow()

        XCTAssertFalse(window.performKeyEquivalent(with: try key("c", in: panel)))

        XCTAssertEqual(source.asked, 0)
    }

    // MARK: Edit › Copy

    func testTheEditMenuLetsLiveTextTakeItsCopy() throws {
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)

        XCTAssertTrue(edit.delegate === LiveTextEditMenu.shared)
        let copy = try XCTUnwrap(edit.items.first { $0.identifier == LiveTextEditMenu.copyIdentifier })
        XCTAssertEqual(copy.action, #selector(NSText.copy(_:)))
        XCTAssertEqual(copy.keyEquivalent, "c")
    }

    func testEditCopyThatWouldReachAnImageCopiesThroughKeeptide() throws {
        let (window, source) = makeWindow()
        let edit = LiveTextEditMenu(notificationCenter: NotificationCenter())
        edit.standardTarget = { window.firstResponder }
        edit.keyWindow = { window }
        let (menu, copy) = makeEditMenu()

        edit.menuNeedsUpdate(menu)

        // Sent to the Edit menu's own target only, never down the responder chain, where VisionKit would take it.
        let target = try XCTUnwrap(copy.target as? LiveTextEditMenu, "Copy still goes to the responder chain")
        XCTAssertTrue(target === edit)
        XCTAssertTrue(edit.validateMenuItem(copy))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: target, from: copy))
        XCTAssertEqual(source.asked, 1)
        source.canCopyLiveTextSelection = false
        XCTAssertFalse(edit.validateMenuItem(copy), "With nothing selected in the image, Copy is dimmed")
    }

    func testEditCopyThatWouldReachAnImageBehindAnotherWindowIsDimmed() throws {
        let (window, source) = makeWindow()
        let panel = makePlainWindow()
        let edit = LiveTextEditMenu(notificationCenter: NotificationCenter())
        // As when quick access's panel has the keys and nothing in it takes Copy: it would go on to the library.
        edit.standardTarget = { window.firstResponder }
        edit.keyWindow = { panel }
        let (menu, copy) = makeEditMenu()

        edit.menuNeedsUpdate(menu)

        let target = try XCTUnwrap(copy.target as? LiveTextEditMenu, "Copy still goes to the responder chain")
        XCTAssertFalse(edit.validateMenuItem(copy), "It would copy an image the person isn't looking at")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: target, from: copy))
        XCTAssertEqual(source.asked, 0)
    }

    func testEditCopyElsewhereIsTheStandardCopy() throws {
        let (window, _) = makeWindow()
        let text = NSTextView()
        window.contentView?.addSubview(text)
        var standardTarget: AnyObject? = window.firstResponder
        let edit = LiveTextEditMenu(notificationCenter: NotificationCenter())
        edit.standardTarget = { standardTarget }
        edit.keyWindow = { window }
        let (menu, copy) = makeEditMenu()
        edit.menuNeedsUpdate(menu)
        XCTAssertNotNil(copy.target)

        standardTarget = text
        edit.menuNeedsUpdate(menu)

        XCTAssertNil(copy.target)
        XCTAssertEqual(copy.action, #selector(NSText.copy(_:)))
    }

    func testAnEditCopyMeantForAnImageThatNoLongerHasTheKeysIsSentOnAsTheStandardOne() throws {
        let (window, source) = makeWindow()
        let text = NSTextView()
        text.string = "Synthetic"
        text.setSelectedRange(NSRange(location: 0, length: 9))
        window.contentView?.addSubview(text)
        var standardTarget: AnyObject? = window.firstResponder
        var sentOn = 0
        let edit = LiveTextEditMenu(notificationCenter: NotificationCenter())
        edit.standardTarget = { standardTarget }
        edit.keyWindow = { window }
        edit.sendStandardCopy = { _ in sentOn += 1 }
        let (menu, copy) = makeEditMenu()
        edit.menuNeedsUpdate(menu)
        standardTarget = text

        let target = try XCTUnwrap(copy.target as? LiveTextEditMenu)
        XCTAssertTrue(edit.validateMenuItem(copy), "The text that has the keys takes Copy")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: target, from: copy))

        XCTAssertEqual(sentOn, 1)
        XCTAssertEqual(source.asked, 0)
    }

    func testAnEditCopyMeantForAnImageIsOnlySentOnWhereItWouldBeTaken() throws {
        let (window, source) = makeWindow()
        let text = NSTextView()
        text.string = "Synthetic"
        window.contentView?.addSubview(text)
        var standardTarget: AnyObject? = window.firstResponder
        var sentOn = 0
        let edit = LiveTextEditMenu(notificationCenter: NotificationCenter())
        edit.standardTarget = { standardTarget }
        edit.keyWindow = { window }
        edit.sendStandardCopy = { _ in sentOn += 1 }
        let (menu, copy) = makeEditMenu()
        edit.menuNeedsUpdate(menu)
        // Nothing is selected in the text that has the keys now, as AppKit would ask it first.
        standardTarget = text

        let target = try XCTUnwrap(copy.target as? LiveTextEditMenu)
        XCTAssertFalse(edit.validateMenuItem(copy))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: target, from: copy))
        standardTarget = nil
        XCTAssertFalse(edit.validateMenuItem(copy), "Nothing takes Copy")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: target, from: copy))

        XCTAssertEqual(sentOn, 0, "It beeps instead")
        XCTAssertEqual(source.asked, 0)
    }

    func testTheEditMenusCopyIsBroughtUpToDateAsAWindowBecomesKey() throws {
        // AppKit brings a menu up to date as it opens, but not before it looks in it for a shortcut, such as one given
        // to Copy in System Settings.
        let (window, _) = makeWindow()
        let center = NotificationCenter()
        let edit = LiveTextEditMenu(notificationCenter: center)
        edit.standardTarget = { window.firstResponder }
        edit.keyWindow = { window }
        let (menu, copy) = makeEditMenu()
        edit.editMenu = menu

        center.post(name: NSWindow.didBecomeKeyNotification, object: window)

        XCTAssertTrue(copy.target === edit)
    }

    func testTheLibraryWindowSaysWhenItsFirstResponderChanges() throws {
        let (window, _) = makeWindow()
        var changes = 0
        window.onFirstResponderChange = { changes += 1 }

        XCTAssertTrue(window.makeFirstResponder(window.contentView))

        XCTAssertEqual(changes, 1)
    }

    func testTheLibraryWindowBringsTheEditMenusCopyUpToDateAsItsFirstResponderChanges() throws {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let window = try XCTUnwrap(controller.window as? LibraryWindow)
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)

        XCTAssertNotNil(window.onFirstResponderChange)
        XCTAssertTrue(LiveTextEditMenu.shared.editMenu === edit)
    }

    // MARK: The image's view

    func testLinksAndAddressesInTheImageOfferNoCopyOfTheirOwn() {
        // Data detectors' menus copy links, addresses and numbers to the pasteboard themselves: only text is offered.
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: false)

        XCTAssertEqual(view.overlay.preferredInteractionTypes, .textSelection)
    }

    func testCopyingTakesTheTextSelectedInTheImage() async throws {
        var copied: [String] = []
        let view = try await analyzedView(onCopy: { copied.append($0) })
        XCTAssertFalse(view.canCopyLiveTextSelection, "Nothing is selected yet")
        view.copyLiveTextSelection()
        XCTAssertEqual(copied, [], "With nothing selected, it beeps")

        try select("Second synthetic line 2026", in: view)

        XCTAssertTrue(view.canCopyLiveTextSelection)
        view.copyLiveTextSelection()
        XCTAssertEqual(copied, ["Second synthetic line 2026"])
    }

    func testVisionKitsViewForSelectedTextIsFoundInTheImage() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        let window = try XCTUnwrap(view.window)
        func takingCopy(_ view: NSView) -> [NSView] {
            (view.acceptsFirstResponder && view.responds(to: #selector(NSText.copy(_:))) ? [view] : [])
                + view.subviews.flatMap(takingCopy)
        }
        let selection = try XCTUnwrap(takingCopy(view.overlay).first, "VisionKit has no view taking Copy here")

        XCTAssertTrue(window.makeFirstResponder(selection))
        try select("Second synthetic line 2026", in: view)

        XCTAssertTrue(LiveTextKeys.source(in: window) === view, "⌘C and Edit › Copy would find the image")
        XCTAssertTrue(view.canCopyLiveTextSelection)
    }

    func testTheMenusCopyCopiesThroughKeeptide() async throws {
        var copied: [String] = []
        let view = try await analyzedView(onCopy: { copied.append($0) })
        try select("Second synthetic line 2026", in: view)
        let (menu, copy, lookUp) = makeImageMenu()
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                     timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: 1))

        let shown = view.overlayView(view.overlay, updatedMenuFor: menu, for: event, at: .zero)

        XCTAssertTrue(shown === menu)
        // Copy is sent to the image's view only, never down the responder chain, where VisionKit would take it.
        let target = try XCTUnwrap(copy.target as? LiveTextImageView, "Copy still goes to VisionKit")
        XCTAssertTrue(target === view)
        XCTAssertTrue(view.validateMenuItem(copy))
        let action = try XCTUnwrap(copy.action)
        XCTAssertNotEqual(action, #selector(NSText.copy(_:)))
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: copy))
        XCTAssertEqual(copied, ["Second synthetic line 2026"])
        XCTAssertNil(lookUp.target, "The rest of the menu is VisionKit's")
        XCTAssertEqual(lookUp.action, #selector(NSResponder.showContextHelp(_:)))
        view.overlay.resetSelection()
        XCTAssertFalse(view.validateMenuItem(copy), "With nothing selected, Copy is dimmed")
    }

    func testTheMenusCopyIsTakenAgainAsTheMenuOpens() {
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: false)
        let (menu, copy, lookUp) = makeImageMenu()

        view.overlayView(view.overlay, willOpen: menu)

        XCTAssertTrue(copy.target === view, "VisionKit may change the menu after giving it to its delegate")
        XCTAssertNil(lookUp.target)
    }

    func testOtherItemsAreNotDimmedByTheImage() {
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: false)
        let other = NSMenuItem(title: "Help", action: #selector(NSResponder.showContextHelp(_:)), keyEquivalent: "")

        XCTAssertTrue(view.validateMenuItem(other))
    }

    func testTheImageItselfIsNotCopiedByEditCopy() throws {
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: false)
        view.show(try syntheticImage(["Synthetic"]), pointSize: CGSize(width: 300, height: 150),
                  accessibilityLabel: "Synthetic image")
        let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")

        XCTAssertNotNil(view.imageView.image)
        XCTAssertFalse(view.imageView.validateMenuItem(copy), "Edit › Copy would copy the whole image")
    }

    func testALaterImageIsNeverGivenAnEarlierImagesAnalysis() async throws {
        try XCTSkipUnless(ImageAnalyzer.isSupported, "Live Text isn't supported on this Mac")
        let first = try syntheticImage(["First synthetic image"])
        let second = try syntheticImage(["Second synthetic image"])
        let firstAnalysis = try await analysis(of: first)
        let secondAnalysis = try await analysis(of: second)
        let gate = Gate()
        var firstStarted = false
        var firstReturned = false
        var firstWasStopped = false
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: true, settle: .zero) { image in
            guard image === first else { return secondAnalysis }
            firstStarted = true
            await gate.wait()
            firstWasStopped = Task.isCancelled
            firstReturned = true
            return firstAnalysis
        }
        host(view)

        view.show(first, pointSize: CGSize(width: 600, height: 300), accessibilityLabel: "First")
        await waitUntil("the first analysis started") { firstStarted }
        view.show(second, pointSize: CGSize(width: 600, height: 300), accessibilityLabel: "Second")

        await waitUntil("the second is analyzed") { view.overlay.analysis === secondAnalysis }
        gate.open()
        await waitUntil("the first analysis ended") { firstReturned }
        // A few turns of the main actor, for an analysis that would land late.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(view.overlay.analysis === secondAnalysis)
        XCTAssertTrue(firstWasStopped, "The first image's analysis was stopped as the second showed")
    }

    func testAnImageShownOnlyBrieflyIsNotAnalyzed() async throws {
        let first = try syntheticImage(["First"])
        let second = try syntheticImage(["Second"])
        var asked: [String] = []
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: true, settle: .seconds(1)) { image in
            asked.append(image === first ? "first" : "second")
            throw CancellationError()
        }

        // A tenth of a second apart, as when the arrow keys move through a list of images.
        view.show(first, pointSize: CGSize(width: 300, height: 150), accessibilityLabel: "First")
        try await Task.sleep(for: .milliseconds(100))
        view.show(second, pointSize: CGSize(width: 300, height: 150), accessibilityLabel: "Second")

        await waitUntil("the second is asked about") { asked.contains("second") }
        XCTAssertEqual(asked, ["second"])
    }

    func testTheSameImageShownAgainIsNotAnalyzedAgain() async throws {
        let gate = Gate()
        var asked = 0
        var wasStopped: Bool?
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: true, settle: .zero) { _ in
            asked += 1
            await gate.wait()
            wasStopped = Task.isCancelled
            throw CancellationError()
        }
        let image = try syntheticImage(["Synthetic"])
        view.show(image, pointSize: CGSize(width: 300, height: 150), accessibilityLabel: "Synthetic image")
        await waitUntil("its analysis started") { asked == 1 }

        // As SwiftUI updates the view, the same image is shown again.
        view.show(image, pointSize: CGSize(width: 300, height: 150), accessibilityLabel: "Synthetic image")
        gate.open()

        await waitUntil("the analysis ended") { wasStopped != nil }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(wasStopped, false, "Its analysis went on")
    }

    func testStoppingStopsTheAnalysisUnderWay() async throws {
        let gate = Gate()
        var started = false
        var wasStopped: Bool?
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: true, settle: .zero) { _ in
            started = true
            await gate.wait()
            wasStopped = Task.isCancelled
            throw CancellationError()
        }
        view.show(try syntheticImage(["Synthetic"]), pointSize: CGSize(width: 300, height: 150),
                  accessibilityLabel: "Synthetic image")
        await waitUntil("the analysis started") { started }

        view.stopAnalyzing()
        gate.open()

        await waitUntil("the analysis ended") { wasStopped != nil }
        XCTAssertEqual(wasStopped, true)
    }

    func testNothingIsAnalyzedWhereLiveTextIsNotSupported() async throws {
        var asked = 0
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: false, settle: .zero) { _ in
            asked += 1
            throw CancellationError()
        }

        view.show(try syntheticImage(["Synthetic"]), pointSize: CGSize(width: 300, height: 150),
                  accessibilityLabel: "Synthetic image")

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(asked, 0)
        XCTAssertNotNil(view.imageView.image, "The image still shows")
    }

    // MARK: A line marked from the Extract Text column

    func testALineIsFoundInTheImagesTextWhateverItsSpacingAndCase() {
        let text = "Synthetic Live Text line\nSecond synthetic line 2026"

        XCTAssertEqual(found("Second  synthetic\nline 2026", in: text), "Second synthetic line 2026")
        XCTAssertEqual(found("text line second", in: text), "Text line\nSecond",
                       "Across a line break the image has and the column hasn't, in another case")
        XCTAssertEqual(found("使用Keeptide复制", in: "说明\n使用 Keeptide 复制"), "使用 Keeptide 复制",
                       "Chinese and Latin spaced otherwise")
        XCTAssertEqual(found("a+b (c) [d]", in: "Price a+b (c) [d]"), "a+b (c) [d]", "Taken as written")
        XCTAssertNil(found("Not in the image", in: text))
        XCTAssertNil(found("  ", in: text))
        XCTAssertEqual(found("使用，复制", in: "说明\n使用,复制"), "使用,复制", "Punctuation of either width")
    }

    func testAWholeLineEndsAtAnyLineBreak() {
        let text = "see 20 items\r\n20"

        XCTAssertEqual(offset(of: "20", in: text), text.count - 2)
    }

    func testAWholeLineOfTheImageIsPreferredToAPartOfOne() {
        // Before it, "20" stands as a word of a longer line, and inside "200" and "2026".
        let text = "Total 200\nsee 20 items\n2026\n20"

        XCTAssertEqual(offset(of: "20", in: text), text.count - 2)
    }

    func testAPartOfALineNeitherStartsNorEndsInsideAWordOrANumber() {
        let text = "Within reach, 2026\nlog in to 20 more"

        XCTAssertEqual(offset(of: "in", in: text), text.distance(from: text.startIndex, to: text.range(of: " in ")!.lowerBound) + 1)
        XCTAssertEqual(offset(of: "20", in: text), text.distance(from: text.startIndex, to: text.range(of: " 20 ")!.lowerBound) + 1)
        XCTAssertEqual(found("复制", in: "使用复制功能"), "复制", "Chinese has no spaces to bound it")
    }

    func testARepeatedLineIsFoundAtItsPlace() {
        let text = "Yes\nNo\nYes"

        XCTAssertEqual(offset(of: "Yes", occurrence: 0, in: text), 0)
        XCTAssertEqual(offset(of: "Yes", occurrence: 1, in: text), 7)
        XCTAssertEqual(offset(of: "Yes", occurrence: 5, in: text), 7, "One the image hasn't is taken as its last")
    }

    func testALinePointedAtInTheColumnIsMarkedOnTheImage() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        try select("Synthetic Live Text line", in: view)

        view.mark(line("Second synthetic line 2026"))
        XCTAssertEqual(view.overlay.selectedText, "Second synthetic line 2026")

        view.mark(nil)
        XCTAssertEqual(view.overlay.selectedText, "Synthetic Live Text line", "The person's own selection comes back")
    }

    func testALineNotInTheImageMarksNothing() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        try select("Synthetic Live Text line", in: view)

        view.mark(line("Not in the image"))

        XCTAssertEqual(view.overlay.selectedText, "Synthetic Live Text line")
    }

    func testALinePointedAtBeforeTheImageIsAnalyzedIsMarkedOnceItIs() async throws {
        try XCTSkipUnless(ImageAnalyzer.isSupported, "Live Text isn't supported on this Mac")
        let image = try syntheticImage(["Synthetic Live Text line", "Second synthetic line 2026"])
        let made = try await analysis(of: image)
        try XCTSkipUnless(made.transcript.contains("Second synthetic line 2026"),
                          "Live Text read the synthetic image otherwise on this Mac")
        let gate = Gate()
        let view = LiveTextImageView(onCopy: { _ in }, isSupported: true, settle: .zero) { _ in
            await gate.wait()
            return made
        }
        host(view)
        view.show(image, pointSize: CGSize(width: 600, height: 300), accessibilityLabel: "Synthetic image")

        view.mark(line("Second synthetic line 2026"))
        gate.open()

        await waitUntil("the image is analyzed") { view.overlay.analysis === made }
        XCTAssertEqual(view.overlay.selectedText, "Second synthetic line 2026")
    }

    func testNothingIsMarkedWhileTheImageHasTheKeys() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        try giveTheKeys(to: view)
        try select("Synthetic Live Text line", in: view)

        view.mark(line("Second synthetic line 2026"))

        XCTAssertEqual(view.overlay.selectedText, "Synthetic Live Text line", "The person works in the image itself")
    }

    func testMarkingLeavesTheKeysWhereTheyAre() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        let window = try XCTUnwrap(view.window)
        let elsewhere = FocusableView()
        window.contentView?.addSubview(elsewhere)
        XCTAssertTrue(window.makeFirstResponder(elsewhere))

        view.mark(line("Second synthetic line 2026"))

        XCTAssertTrue(window.firstResponder === elsewhere)
        XCTAssertEqual(view.overlay.selectedText, "Second synthetic line 2026")
    }

    func testCopyingDuringAMarkTakesThePersonsOwnSelection() async throws {
        var copied: [String] = []
        let view = try await analyzedView(onCopy: { copied.append($0) })
        view.mark(line("Second synthetic line 2026"))
        XCTAssertFalse(view.canCopyLiveTextSelection, "Nothing the person selected")
        view.mark(nil)
        try select("Synthetic Live Text line", in: view)

        view.mark(line("Second synthetic line 2026"))

        XCTAssertTrue(view.canCopyLiveTextSelection)
        view.copyLiveTextSelection()
        XCTAssertEqual(copied, ["Synthetic Live Text line"])
    }

    func testASelectionMadeDuringAMarkStaysAsTheMarkGoes() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        view.mark(line("Second synthetic line 2026"))

        // As when the person selects all with the keyboard while the pointer rests on the column.
        try select("Synthetic Live Text line", in: view)
        view.mark(nil)

        XCTAssertEqual(view.overlay.selectedText, "Synthetic Live Text line")
    }

    func testQuickAccessDoesntFollowThePointerInItsTextColumn() {
        let column = TextInImageColumn(column: .loading, pixelSize: nil, isJustMade: false, engine: .onThisMac,
                                       usage: nil, onCommand: { _ in },
                                       onCopy: { _ in })

        XCTAssertNil(column.onHoverLine)
    }

    func testAMarkOverSeveralLinesGivesThePersonsSelectionBack() async throws {
        var copied: [String] = []
        let view = try await analyzedView(onCopy: { copied.append($0) })
        try select("Live Text", in: view)

        view.mark(line("Synthetic Live Text line Second synthetic line 2026"))
        XCTAssertTrue(view.overlay.selectedText.contains("Second synthetic line 2026"), "Both lines are marked")
        view.copyLiveTextSelection()
        view.mark(nil)

        XCTAssertEqual(copied, ["Live Text"])
        XCTAssertEqual(view.overlay.selectedText, "Live Text")
    }

    func testASelectionClearedDuringAMarkLeavesThePersonsToComeBack() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        try select("Synthetic Live Text line", in: view)
        view.mark(line("Second synthetic line 2026"))

        // As when VisionKit clears the selection itself.
        view.overlay.selectedRanges = []
        view.mark(nil)

        XCTAssertEqual(view.overlay.selectedText, "Synthetic Live Text line")
    }

    func testTheMarkFollowsTheKeysIntoAndOutOfTheImage() async throws {
        let window = LibraryWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled],
                                   backing: .buffered, defer: false)
        let view = try await analyzedView(onCopy: { _ in }, in: window)
        let elsewhere = FocusableView()
        window.contentView?.addSubview(elsewhere)
        XCTAssertTrue(window.makeFirstResponder(elsewhere))
        try select("Synthetic Live Text line", in: view)
        view.mark(line("Second synthetic line 2026"))
        XCTAssertEqual(view.overlay.selectedText, "Second synthetic line 2026")

        try giveTheKeys(to: view)
        XCTAssertEqual(view.overlay.selectedText, "Synthetic Live Text line",
                       "The person works in the image: their own selection comes back")

        XCTAssertTrue(window.makeFirstResponder(elsewhere))
        XCTAssertEqual(view.overlay.selectedText, "Second synthetic line 2026", "The line pointed at is marked again")
    }

    func testAnotherImageIsNotGivenTheSelectionOfTheLast() async throws {
        let view = try await analyzedView(onCopy: { _ in })
        try select("Synthetic Live Text line", in: view)
        view.mark(line("Second synthetic line 2026"))

        // Longer than the first image's selected line, so that ranges kept from the first would select something here.
        view.show(try syntheticImage(["Another synthetic image here"]), pointSize: CGSize(width: 600, height: 300),
                  accessibilityLabel: "Another synthetic image")
        await waitUntil("the other image is analyzed", timeout: .seconds(30)) {
            view.overlay.text.contains("Another")
        }
        view.mark(nil)

        XCTAssertFalse(view.overlay.hasActiveTextSelection, "The last image's selection isn't given to this one")
    }

    // MARK: Helpers

    /// A library window whose first responder is inside a stand-in for an image with text selected in it.
    private func makeWindow() -> (LibraryWindow, FakeLiveTextView) {
        let window = LibraryWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        let source = FakeLiveTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let inner = FocusableView(frame: source.bounds)
        source.addSubview(inner)
        window.contentView?.addSubview(source)
        XCTAssertTrue(window.makeFirstResponder(inner))
        return (window, source)
    }

    private func makePlainWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        return window
    }

    /// A key going down in `window`: C's key for "c", "C" and the Cyrillic "с", V's for "v".
    private func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = .command, isRepeat: Bool = false,
                     in window: NSWindow) throws -> NSEvent {
        let keyCode: UInt16 = characters.lowercased() == "v" ? 9 : 8
        return try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, characters: characters,
                                              charactersIgnoringModifiers: characters, isARepeat: isRepeat,
                                              keyCode: keyCode))
    }

    /// The Edit menu's Copy, as the menu bar has it.
    private func makeEditMenu() -> (NSMenu, NSMenuItem) {
        let menu = NSMenu(title: "Edit")
        let copy = menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copy.identifier = LiveTextEditMenu.copyIdentifier
        return (menu, copy)
    }

    /// The image's menu as VisionKit makes it, in part: its Copy goes to the first responder, VisionKit's own view.
    private func makeImageMenu() -> (NSMenu, NSMenuItem, NSMenuItem) {
        let menu = NSMenu()
        let copy = menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        let lookUp = menu.addItem(withTitle: "Look Up", action: #selector(NSResponder.showContextHelp(_:)),
                                  keyEquivalent: "")
        return (menu, copy, lookUp)
    }

    /// The image's view in a window, with a synthetic image of two lines analyzed. Skipped where Live Text can't
    /// analyze it, or reads it otherwise.
    private func analyzedView(onCopy: @escaping @MainActor (String) -> Void,
                              in window: NSWindow? = nil) async throws -> LiveTextImageView {
        try XCTSkipUnless(ImageAnalyzer.isSupported, "Live Text isn't supported on this Mac")
        let image = try syntheticImage(["Synthetic Live Text line", "Second synthetic line 2026"])
        let made = try await analysis(of: image)
        try XCTSkipUnless(made.transcript.contains("Second synthetic line 2026"),
                          "Live Text read the synthetic image otherwise on this Mac")
        let view = LiveTextImageView(onCopy: onCopy, isSupported: true, settle: .zero)
        host(view, in: window)
        view.show(image, pointSize: CGSize(width: 600, height: 300), accessibilityLabel: "Synthetic image")
        await waitUntil("the image is analyzed", timeout: .seconds(30)) { !view.overlay.text.isEmpty }
        return view
    }

    /// The image analyzed for its text, or a skip where Live Text can't analyze it.
    private func analysis(of image: CGImage) async throws -> ImageAnalysis {
        do {
            return try await LiveTextImageView.analyzeText(image)
        } catch {
            throw XCTSkip("Live Text couldn't analyze a synthetic image on this Mac: \(error)")
        }
    }

    private func line(_ text: String) -> PointedLine {
        PointedLine(text: text, occurrence: 0)
    }

    /// The text of the image where a line is found, or nil.
    private func found(_ text: String, occurrence: Int = 0, in image: String) -> String? {
        LiveTextImageView.range(of: PointedLine(text: text, occurrence: occurrence), in: image).map { String(image[$0]) }
    }

    /// Where a line is found in the image's text, in characters from its start, or nil.
    private func offset(of text: String, occurrence: Int = 0, in image: String) -> Int? {
        LiveTextImageView.range(of: PointedLine(text: text, occurrence: occurrence), in: image)
            .map { image.distance(from: image.startIndex, to: $0.lowerBound) }
    }

    /// Makes VisionKit's view for selected text the window's first responder, as a click in the image's text does.
    private func giveTheKeys(to view: LiveTextImageView) throws {
        func takingCopy(_ view: NSView) -> [NSView] {
            (view.acceptsFirstResponder && view.responds(to: #selector(NSText.copy(_:))) ? [view] : [])
                + view.subviews.flatMap(takingCopy)
        }
        let selection = try XCTUnwrap(takingCopy(view.overlay).first, "VisionKit has no view taking Copy here")
        XCTAssertTrue(try XCTUnwrap(view.window).makeFirstResponder(selection))
    }

    private func select(_ line: String, in view: LiveTextImageView) throws {
        let range = try XCTUnwrap(view.overlay.text.range(of: line))
        view.overlay.selectedRanges = [range]
    }

    private func host(_ view: NSView, in given: NSWindow? = nil) {
        let window = given ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled],
                                       backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        window.contentView?.addSubview(view)
    }

    /// Black lines of text on white, 1,200 × 600 pixels.
    private func syntheticImage(_ lines: [String]) throws -> CGImage {
        let size = CGSize(width: 1_200, height: 600)
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 64, weight: .medium),
                                                         .foregroundColor: NSColor.black]
        for (index, line) in lines.enumerated() {
            (line as NSString).draw(at: NSPoint(x: 80, y: 380 - 200 * CGFloat(index)), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(context.makeImage())
    }
}

/// Stands in for an image with Live Text: it says whether text is selected, and counts how often it was asked to copy.
@MainActor
private final class FakeLiveTextView: NSView, LiveTextSelectionSource {
    var canCopyLiveTextSelection = true
    var asked = 0

    func copyLiveTextSelection() { asked += 1 }
}

private final class FocusableView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

/// Holds those who wait until it opens.
@MainActor
private final class Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
