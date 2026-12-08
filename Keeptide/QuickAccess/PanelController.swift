import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The quick access panel: a borderless, see-through, non-activating window around the band. It owns the window,
/// where the keys go among the search field, the filters and the strip, and what each command does.
/// `QuickAccessBandView` draws the band and `QuickAccessState` holds what it shows. The panel never activates Keeptide:
/// for a paste it hides, leaving the keys with the window it pastes into, and closes once the paste is done.
@MainActor
final class PanelController: NSWindowController, NSWindowDelegate {
    let state: QuickAccessState
    private let preferences: QuickAccessPreferences
    private let searchField = QuickAccessSearchField()
    private lazy var toolbar = QuickAccessToolbar(field: searchField)
    private var listNavigation: QuickAccessListNavigation { toolbar.lists }
    private var filterButton: QuickAccessFilterButton { toolbar.filterButton }
    private let strip = QuickAccessStripView()
    /// The light behind the selected card, kept where the card rests.
    private let glow = QuickAccessGlowView()
    private let applicationNames = ApplicationNames()
    private var hosting: NSHostingView<QuickAccessBandView>?
    private lazy var fieldEditor: QuickAccessFieldEditor = {
        let editor = QuickAccessFieldEditor()
        editor.isFieldEditor = true
        return editor
    }()
    private(set) var isSessionOpen = false
    /// Whether the panel is off screen for a paste while its session goes on, for the check before ⌘V. It gives up the
    /// keys as it hides, which does not close it; the paste's end does.
    private(set) var isHiddenForPaste = false
    /// Says what an action did, where the band was, as the panel closes.
    let toast = CopyToastController(duration: PanelController.toastDuration(for: .copied))
    /// Return and keypad Enter while they are down in the panel, by key code, and `returnMayBeDown` while either may be.
    /// A paste waits until they are up, and the panel does not close while one is down: hidden or gone, it would leave
    /// a held key's repeats to the app below, where a terminal would run what was pasted, or the line typed there.
    /// The panel forgets them as it closes, since it no longer sees them come up.
    private var heldReturnKeys: Set<UInt16> = []
    /// Stands in `heldReturnKeys` for Return or keypad Enter when a menu item that pastes was chosen neither with the
    /// pointer nor with either key: one of them may still be down. It is a guess for that one choice. It goes when
    /// either key comes up, when the action ends with the panel still open, when the pointer acts, and when the panel
    /// opens a session; keys the panel saw go down stay.
    private static let returnMayBeDown = UInt16.max
    /// How long a paste waits for Return to come up before it copies instead.
    static let returnReleaseWait: Duration = .seconds(1)
    /// Set when an action ended while Return or keypad Enter was down: the session is over, but the panel stays on
    /// screen with the keys, which drop the key's repeats, until the key comes up. Then it closes and says what the
    /// action did, where the band was. Escape or a click beside the panel closes it as at any other time.
    private var closingOnceReturnIsUp: (completion: QuickAccessCompletion, band: NSRect)?
    /// The visible area of the screen the panel opens on and the frame sizes for it, settled each time it opens.
    private var visibleFrame: NSRect
    /// A visible area given for tests in place of the screen's.
    private let fixedVisibleFrame: NSRect?
    private var metrics: StripMetrics
    /// Where the band is on screen, for the copy confirmation.
    private var bandFrame = NSRect.zero
    /// What the panel shows in its window: the band, and the preview card while it is open. A click anywhere else
    /// falls on the room left around them for the band's shadow.
    private var contentFrames: [NSRect] = []
    private var previewFrameInWindow: NSRect?
    /// Whether the strip's last row is the oldest there is: not while a search is still scanning, nor while another
    /// page may follow. While a new query has brought no rows yet, the rows still on screen keep what they had.
    private var oldestIsLoaded = true
    /// The key last posted again for the search field. Posting copies an event, so the copy is known by when
    /// it was pressed and which key it is; no two presses share a time.
    private var repostedKey: (timestamp: TimeInterval, keyCode: UInt16)?
    /// When ⌘⌫ last went to text rather than to the selection, and how long after it ⌘⌫ in the emptied search field
    /// still means the text.
    private var lastTextCommandDelete: TimeInterval?
    private static let textCommandDeleteGrace: TimeInterval = 1
    /// The moves on the window's undo stack, oldest first: the stack holds them only weakly.
    private var undoableMoves: [MoveUndo] = []
    /// Counts the panel's changes, so ⌘Z can tell whether a move or typing came last: `lastTyping` is the count when
    /// the search field's text last changed other than by its own undo.
    private var changeCount = 0
    private var lastTyping = 0
    private var undoingTyping = false
    /// Whether the keys came to the search field with Tab, ⇧Tab or ↑, so that its circle is ringed even while it is
    /// folded. Keys the field has from the start, as the panel opens, leave the circle as it is.
    private var searchReachedByKeyboard = false
    /// The list the cards were last shown for, and whether the first page of a new one is still to come.
    private var listShown = QuickAccessList.all
    private var awaitsNewListPage = false
    /// Shows the actions menu. Tests replace it, since a real menu waits for a choice.
    var presentActionMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// Whether changes of list come without the cards' fade, as Reduce Motion asks.
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Shows the filter button's menu, or More's with the collections that did not fit. Tests catch them here.
    var presentToolbarMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// Shows the language menu. Tests replace it, as they do the actions menu.
    var presentLanguageMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// Where the translation's title is in the band, as SwiftUI last laid it out: the language menu opens below it.
    private var languageTitleFrame: CGRect?
    /// Shows the engine menu below a result column's subtitle. Tests replace it, as they do the language menu.
    var presentEngineMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// Where the result column's subtitle is in the band, as SwiftUI last laid it out while it was the menu of engines:
    /// the engine menu opens below it.
    private var engineSubtitleFrame: CGRect?
    /// Shows the ⋯ menu. Tests replace it, as they do the actions menu.
    var presentMoreMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// The ⋯ menu's Open Library and Settings…, which the app points at its own commands.
    var onOpenLibrary: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    /// What a failed request to a cloud model offers: Settings › AI, which the app opens on that tab.
    var onOpenAISettings: (() -> Void)?
    /// What a request a provider turned away for the account's credit or spending limit offers: the page of the account
    /// that sets it right, which the app opens in a browser.
    var onOpenAccountPage: ((URL) -> Void)?
    /// Show in Library: the selected clip's exact content identity, and whether the library shows the snippet it was
    /// saved as rather than the clip, as it does for a snippet's card and a clip saved as one.
    var onOpenInLibrary: ((ContentRef, Bool) -> Void)?
    var onOpenInLibraryForNaming: ((ContentRef, Bool) -> Void)?
    /// New Snippet: the collection the panel lists, where the new snippet goes; nil for Unfiled.
    var onNewSnippet: ((CollectionID?) -> Void)?
    /// The actions menu's Enable Direct Paste…, once the panel has closed. The app explains it and asks for access,
    /// which takes Keeptide to the front: the panel never does that itself.
    var onEnableDirectPaste: (() -> Void)?
    var onShowPasteQueue: (() -> Void)?
    var onShowPromptTemplate: ((TemplateUseCoordinator) -> Void)?
    /// Why new copies are not kept, which the toolbar says after the filters, or nil while they are. The app reads it
    /// from the capture session. `update()` reads it, so the panel follows the session as it changes, and VoiceOver
    /// hears it as it appears or changes while the panel is open.
    var captureNotice: () -> String? = { nil }
    /// Reads `message` out to VoiceOver. Tests replace it to hear what is read.
    var announce: (String) -> Void = { _ in }
    /// What `update()` says as a recognition ends without text.
    private var textColumnEndings = ResultColumnEndings()
    private var translationColumnEndings = ResultColumnEndings()
    /// The image whose text VoiceOver last heard is recognized before it is translated, while the column says so.
    private var announcedRecognizingFirst: ContentRef?
    /// The question a result column showed when the panel last followed the state, which VoiceOver heard as it showed.
    private var announcedQuestion: AnnouncedQuestion?
    /// A result column a person opened, which VoiceOver hears once it has read what it shows, named for what makes it.
    private var columnToAnnounce: ResultColumn?
    /// How long was left of the wait that held the request a person made as `column` opened on it: said with its name,
    /// once, as it is announced.
    private var openedOnWait: (column: ResultColumn, left: Duration)?

    private struct AnnouncedQuestion: Equatable {
        let ref: ContentRef
        let operation: DerivedTextOperation
        let question: SendQuestion
    }
    /// Tells the input method that the search field's characters moved, as when the search folds or unfolds. Tests replace it
    /// to count the calls.
    var fieldCharactersMoved: (NSTextView) -> Void = { $0.inputContext?.invalidateCharacterCoordinates() }
    /// The event the app is handling now. For a menu item chosen with Return, it is the key-down that chose it, which
    /// the menu took before the panel could see it. Tests replace it.
    var currentEvent: () -> NSEvent? = { NSApp.currentEvent }

    /// `preferences` defaults to a fresh copy for tests; the app passes the one its Settings window edits.
    /// `visibleFrame` stands in for the screen's visible area, so a test can lay the panel out for a screen of its own.
    init(state: QuickAccessState = QuickAccessState(services: { nil }),
         preferences: QuickAccessPreferences = QuickAccessPreferences(), visibleFrame: NSRect? = nil) {
        self.state = state
        self.preferences = preferences
        fixedVisibleFrame = visibleFrame
        self.visibleFrame = visibleFrame ?? Self.workingScreen()?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        metrics = Self.metrics(for: preferences, visibleWidth: self.visibleFrame.width)
        let panel = QuickAccessPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "Keeptide Quick Access"
        panel.identifier = NSUserInterfaceItemIdentifier("KeeptideQuickAccessPanel")
        panel.setAccessibilityIdentifier("KeeptideQuickAccessPanel")
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        // The band draws its own material, edge and shadow, so the window has neither a background nor a shadow.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        let hosting = NSHostingView(rootView: bandView(QuickAccessBandView.Layout(
            metrics: metrics, previewSize: nil, roomBelow: StripLayout.shadowRoom.below
        )))
        // AppKit owns the window's geometry; SwiftUI lays out only what is inside it.
        hosting.sizingOptions = []
        hosting.sceneBridgingOptions = []
        panel.contentView = hosting
        self.hosting = hosting
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.escape() }
        panel.onKeyEquivalent = { [weak self] in self?.handleKeyEquivalent($0) ?? false }
        panel.onUnclaimedKeyEquivalent = { [weak self] in self?.keepFromMenuBar($0) ?? false }
        panel.onFirstResponderChange = { [weak self] in self?.focusChanged() }
        panel.isOutsideContent = { [weak self] point in
            guard let self else { return false }
            return !contentFrames.contains { $0.contains(point) }
        }
        // While a sheet over the panel waits for an answer, a click beside the band goes to AppKit, which keeps the
        // sheet. Hidden for a paste, the panel stays open until the paste is done.
        panel.onClickOutside = { [weak self, weak panel] in
            guard panel?.attachedSheet == nil else { return false }
            guard let self, !isHiddenForPaste else { return true }
            close()
            return true
        }
        panel.onKeyEvent = { [weak self] in self?.followReturnKey($0) }
        panel.onPreviewKeyDown = { [weak self] in self?.handlePreviewKeyDown($0) ?? false }
        panel.onContentMouseDown = { [weak self] point in
            // Over the band, a click closes the preview that lies over it, split or not. Below a command's review,
            // which stands above the band, it goes to the band, as it does with no card at all.
            guard let self, state.isPreviewExpanded, state.commandReview == nil,
                  let previewFrameInWindow, !previewFrameInWindow.contains(point),
                  contentFrames.first?.contains(point) == true else { return false }
            // Dismissal owns this click: it must not also select a clip or activate the copy button beneath it.
            togglePreview()
            return true
        }
        announce = { [weak panel] message in
            guard let panel else { return }
            NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
        connect()
        followState()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        guard let window else { return }
        // Shown again while it waits for Return after an action, the panel opens a session of its own, and what the
        // ended one waited to say no longer applies.
        closingOnceReturnIsUp = nil
        let opening = !isSessionOpen
        if opening {
            // A Return guessed down for the ended session's last choice is no guess for this one.
            forgetGuessedReturn()
            searchField.stringValue = ""
            listNavigation.cursor = 0
            // Settle the screen before this panel takes keyboard focus, and take the settings as they are now. They
            // come before the session opens: the frequent wing leaves out the newest clips the band shows whole beside
            // it as it opens.
            visibleFrame = fixedVisibleFrame ?? Self.workingScreen()?.visibleFrame ?? visibleFrame
            metrics = Self.metrics(for: preferences, visibleWidth: visibleFrame.width)
            strip.ticksEnabled = preferences.trackpadTicks
            state.restoreKeepsLineBreaks(preferences.keepsLineBreaks)
            state.restoreTranslationTarget(preferences.translationTarget, fixed: preferences.fixedTranslationTarget)
            state.translatesAutomatically = preferences.translatesAutomatically
            state.extractsTextAutomatically = preferences.extractsTextAutomatically
            // The app in front is recorded as the paste target before this panel shows (decision 1). How many of the
            // newest clips the band shows whole depends on how many frequent clips stand before them.
            let metrics = metrics
            state.open(frequentWingFirstScreen: preferences.showsFrequentClips
                ? { StripLayout.recentShownWhole(metrics, frequentCount: $0) } : nil)
            update()
            isSessionOpen = true
        }
        window.makeKeyAndOrderFront(nil)
        // The search opens folded, its field holding the keys, so the first key typed is the search's.
        if opening { focusSearchField() }
    }

    /// Ends the session, if it is open, and takes the panel off screen, also when it waits for Return after an action:
    /// what the toast was to say then is said now.
    override func close() {
        let closing = closingOnceReturnIsUp
        guard isSessionOpen || closing != nil else { return }
        closingOnceReturnIsUp = nil
        if isSessionOpen { endSession() }
        heldReturnKeys = []
        window?.makeFirstResponder(nil)
        window?.orderOut(nil)
        if let closing { showToast(for: closing.completion, centeredOn: closing.band) }
    }

    /// Ends the session and the state's, so that nothing in the panel acts any more. It does not move the panel.
    private func endSession() {
        isSessionOpen = false
        isHiddenForPaste = false
        strip.cancelPendingPointerMotion()
        searchReachedByKeyboard = false
        textColumnEndings.reset()
        translationColumnEndings.reset()
        announcedRecognizingFirst = nil
        announcedQuestion = nil
        columnToAnnounce = nil
        openedOnWait = nil
        state.close()
        // The undo stack is the showing's: a move stays in Recently Deleted, where the library recovers it.
        window?.undoManager?.removeAllActions()
        undoableMoves = []
        lastTextCommandDelete = nil
        changeCount = 0
        lastTyping = 0
    }

    /// The shortcut. While a sheet over the shown panel waits for an answer, such as the system's question about
    /// downloading languages, the panel stays, as it does when the sheet takes the keys, and a beep says so: closing
    /// it would take the sheet off screen unanswered. A panel closed with a sheet over it shows again with the sheet.
    func toggle() {
        guard window?.isVisible != true || window?.attachedSheet == nil else { return NSSound.beep() }
        isSessionOpen || closingOnceReturnIsUp != nil ? close() : show()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }

    /// A file-permission sheet temporarily owns the keys while keeping this
    /// preview alive. Unrelated focus changes still end the quick-access session.
    func windowDidResignKey(_ notification: Notification) {
        guard !isHiddenForPaste, window?.attachedSheet == nil else { return }
        close()
    }

    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        (client as? QuickAccessSearchField) === searchField ? fieldEditor : nil
    }

    /// The frame sizes for the card size Settings chose on a screen `visibleWidth` wide, with room around the cards for
    /// the selected card as Settings enlarges it, and below them for the frequent wing's icons while Settings shows the
    /// frequent clips. The panel takes them only as it is made and as it opens, so the band keeps its size while it is
    /// open and a change in Settings shows the next time it opens.
    private static func metrics(for preferences: QuickAccessPreferences, visibleWidth: CGFloat) -> StripMetrics {
        StripLayout.metrics(for: preferences.cardSize, visibleWidth: visibleWidth,
                            showsFrequentClips: preferences.showsFrequentClips, style: preferences.stripStyle)
    }

    /// The main screen, or the one under the pointer when there is none.
    private static func workingScreen() -> NSScreen? {
        NSScreen.main ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.screens.first
    }

    private func connect() {
        searchField.onQueryChange = { [weak self] in
            if let self, !self.undoingTyping {
                self.changeCount += 1
                self.lastTyping = self.changeCount
            }
            self?.state.setQuery($0)
            self?.update()
        }
        searchField.onType = { [weak self] in self?.searchTyped() }
        searchField.onCommand = { [weak self] in self?.perform($0) }
        searchField.onEscape = { [weak self] in self?.applyEscape($0) }
        searchField.escapeContext = { [weak self] in self?.escapeContext ?? QuickAccessEscapeContext() }
        state.announce = { [weak self] in self?.announce($0) }
        toolbar.search.onUnfold = { [weak self] in self?.unfoldSearch() }
        toolbar.search.onClear = { [weak self] in self?.clearSearchText() }
        listNavigation.onCommand = { [weak self] in self?.perform($0) }
        listNavigation.onChoose = { [weak self] in self?.chooseList($0) }
        filterButton.onCommand = { [weak self] in self?.perform($0) }
        filterButton.onOpen = { [weak self] in self?.showFilterMenu() }
        toolbar.copyHint.target = self
        toolbar.copyHint.action = #selector(copyFromToolbar)
        toolbar.moreButton.target = self
        toolbar.moreButton.action = #selector(showMoreMenu)
        strip.onSelect = { [weak self] in
            self?.state.select($0)
            self?.update()
        }
        // As a click's hold ends, the light behind the card moves with it to where it rests.
        strip.onSelectionAnchorMoved = { [weak self] in
            guard let self else { return }
            glow.show(selectedCardGlow(collectionColors: collectionColors))
        }
        strip.onCommand = { [weak self] in self?.perform($0) }
        strip.onActivate = { [weak self] in self?.activate($0, plainText: $1) }
        strip.onVisibleRefsChanged = { [weak self] in self?.loadFramedRows($0, lastOnScreen: $1) }
        strip.onContextMenu = { [weak self] in self?.actionMenu(for: $0) }
        state.onCompleted = { [weak self] in self?.finish($0) }
        state.onShowPromptTemplate = { [weak self] in self?.onShowPromptTemplate?($0) }
        state.onCommandReviewChanged = { [weak self] in self?.commandReviewChanged() }
        state.dismissForPaste = { [weak self] in self?.hideForPaste() }
        state.returnIsDown = { [weak self] in self?.heldReturnKeys.isEmpty == false }
        state.onPreviewCollapsed = { [weak self] in self?.previewCollapsed() }
    }

    // MARK: Following the state

    /// Keeps the panel in step with what the state changes on its own, such as results arriving. Observation
    /// reports a change before it is made, so the panel follows just after; what the panel changes itself it
    /// brings up to date at once.
    private func followState() {
        withObservationTracking {
            update()
        } onChange: { [weak self] in
            Task { @MainActor in self?.followState() }
        }
    }

    /// Capture the queue session at the moment of the click or shortcut, before any asynchronous metadata reads.
    private func enqueueSelection(_ target: QuickAccessState.CopyTarget) {
        guard let queue = state.pasteQueue else { return }
        onShowPasteQueue?()
        guard queue.isWindowVisible() else { return }
        let generation = queue.requestGeneration
        Task { [weak self] in
            guard let self, state.pasteQueue === queue else { return }
            await state.enqueueSelection(target, requestGeneration: generation)
        }
    }

    /// Lays the panel out for the state, then brings the AppKit views up to date: what they show and what
    /// their keys mean.
    private func update() {
        strip.onEnqueue = state.pasteQueue == nil ? nil : { [weak self] id in
            guard let self else { return }
            self.state.select(id)
            guard let target = self.state.copyTarget, target.ref == id.ref else { return }
            self.enqueueSelection(target)
        }
        strip.queuedRefs = Set(state.pasteQueue?.entries.map(\.ref) ?? [])
        layoutPanel()
        let wasExpanded = toolbar.search.isExpanded
        toolbar.setSearchExpanded(state.isSearchExpanded)
        if toolbar.search.isExpanded != wasExpanded, let editor = searchField.currentEditor() as? NSTextView {
            // The field has moved and changed size, so an input method's candidates move with it.
            fieldCharactersMoved(editor)
        }
        if toolbar.search.isExpanded, !wasExpanded {
            // Open, the search is ringed while its field has the keys, however they came. Folded again, it is as the
            // panel opened it until the keyboard brings the keys back.
            searchReachedByKeyboard = false
            toolbar.ringsFoldedSearch = false
        }
        toolbar.search.hasText = !state.query.isEmpty
        toolbar.note = toolbarNote
        toolbar.hasClips = !state.selection.rows.isEmpty
        toolbar.indexNotice = state.indexNotice
        let notice = captureNotice()
        // VoiceOver hears a notice that appears or changes while the panel is open. One already there as it opens is
        // only shown: it would be read each time the panel opens.
        if isSessionOpen, let notice, notice != toolbar.captureNotice { announce(notice) }
        toolbar.captureNotice = notice
        // And a column a person opened, once it has read what it shows.
        announceOpenedColumn()
        // And why a recognition that just ended left the text column without text.
        let textColumn = state.textColumnRef.flatMap { ref in
            state.textColumn.map { (ref: ref, ending: state.textColumnEnding, words: $0.endingWords, isRead: $0.isRead) }
        }
        if let words = textColumnEndings.words(for: textColumn, isOpen: isSessionOpen) { announce(words) }
        // And how a translation that just ended left its column.
        let translationColumn = state.translationColumnRef.flatMap { ref in
            state.translationColumn.map {
                (ref: ref, ending: state.translationColumnEnding, words: $0.endingWords, isRead: $0.isRead)
            }
        }
        if let words = translationColumnEndings.words(for: translationColumn, isOpen: isSessionOpen) {
            announce(words)
        }
        // And, once as it begins, that an image's text is recognized before it is translated: nothing else is said
        // until the translation starts.
        let recognizingFirst = state.translationColumn?.isRecognizingText == true ? state.translationColumnRef : nil
        if isSessionOpen, let ref = recognizingFirst, ref != announcedRecognizingFirst {
            announce(TranslationColumnWords.recognizingFirst)
        }
        announcedRecognizingFirst = recognizingFirst
        // And, once as it shows, what a result column asks before a request goes to a cloud model, with its warning.
        let question = state.shownQuestion.flatMap { question in
            state.shownQuestionSubject.map {
                AnnouncedQuestion(ref: $0.ref, operation: $0.operation, question: question)
            }
        }
        if isSessionOpen, let question, question != announcedQuestion {
            announce([question.question.title, question.question.warning].compactMap { $0 }.joined(separator: " "))
        }
        announcedQuestion = question
        // What the language menu marks follows the text quick access has of the selected clip, which can come with no
        // action of the panel's, as an image's text does when it is recognized.
        if isSessionOpen, state.isPreviewExpanded { state.readTranslationLanguages() }
        // The translation's title is where the language menu opens only while it is laid out.
        if state.translationColumnRef == nil { languageTitleFrame = nil }
        toolbar.reservedNotes = state.possibleActions.map {
            .action(title: $0.primaryTitle, enabled: true, hint: $0.hint)
        }
        listNavigation.queryIsEmpty = state.query.isEmpty
        listNavigation.show(list: state.list, collections: state.collections, unavailable: state.collectionsUnavailable)
        filterButton.queryIsEmpty = state.query.isEmpty
        filterButton.show(favoritesOnly: state.favoritesOnly, kinds: state.kinds)
        toolbar.search.setPrompt(Self.searchPrompt(for: state.list, collectionName: state.collectionName))
        let showsNewList = showsNewListPage()
        strip.queryIsEmpty = state.query.isEmpty
        strip.dimsSideFrames = hasCard
        if state.phase != .loading { oldestIsLoaded = state.selection.isComplete && !state.hasMoreRows }
        let colors = collectionColors
        // What each image's card says of its text, and each text's card of its translation, read here so that the
        // cards follow the jobs.
        let textMark = state.textMarker()
        let textMarks = Dictionary(state.selection.rows.compactMap { row in textMark(row).map { (row.ref, $0) } },
                                   uniquingKeysWith: { first, _ in first })
        let translationMark = state.translationMarker()
        let translationMarks = Dictionary(
            state.selection.rows.compactMap { row in translationMark(row).map { (row.ref, $0) } },
            uniquingKeysWith: { first, _ in first })
        // And each link's card of its page, as far as it was loaded.
        let linkPreview = state.linkPreviewer()
        let linkPreviews = Dictionary(
            state.selection.rows.compactMap { row in linkPreview(row).map { (row.ref, $0) } },
            uniquingKeysWith: { first, _ in first })
        strip.show(state.selection.rows, selection: state.selection.selectedID, details: state.details,
                   metrics: metrics, applicationNames: applicationNames, oldestIsLoaded: oldestIsLoaded,
                   collections: cardCollections, collectionColors: colors, slides: !showsNewList,
                   textMarks: textMarks, translationMarks: translationMarks, linkPreviews: linkPreviews)
        glow.show(selectedCardGlow(collectionColors: colors))
    }

    /// Every collection's colour, which a snippet's card in it takes as its accent, whatever list is shown.
    private var collectionColors: [CollectionID: String] {
        Dictionary(state.collections.map { ($0.id, $0.color) }, uniquingKeysWith: { first, _ in first })
    }

    /// The light behind the selected card where the strip rests it, in the card's own accent, as the strip works it
    /// out for the card: the same collection colours and the same icon. None without a selected card, as in the empty
    /// state, or for a card without an accent.
    private func selectedCardGlow(collectionColors: [CollectionID: String]) -> QuickAccessGlow? {
        guard let row = state.selection.selectedRow, let card = strip.selectionAnchorFrame else { return nil }
        let tint = row.sourceApp.map { HeaderTint.tint(forIconOf: $0, icon: applicationNames.icon(for: $0)) }
        // The strip is as wide as the band and starts at its left end, so the card's middle lies as far into both.
        return QuickAccessGlow.make(row: row, accent: CardAccent(row: row, collectionColors: collectionColors, tint: tint),
                                    cardMidX: card.midX, metrics: metrics)
    }

    /// The collections the cards may name: every one but the one whose list is shown, which every card there is in.
    private var cardCollections: [CollectionID: CollectionSummary] {
        Dictionary(uniqueKeysWithValues: state.collections.filter { state.list != .collection($0.id) }.map { ($0.id, $0) })
    }

    /// What the toolbar's right end says. A refused action's reason answers what was just done, so it comes first;
    /// then what Save as Snippet, or its undo, came to for the selected clip; then a status over clips on screen; then,
    /// with a clip selected, what Return does, under the name the session gives it, with why it only copies when the
    /// user can do something about that. With no clips the empty state says it all. An index that is rebuilding is told
    /// after the filters, and leaves Return's hint in place.
    private var toolbarNote: QuickAccessToolbar.Note {
        if let failure = state.failure { return .failure(failure.message) }
        if let message = state.saveMessage { return .status(message) }
        if !state.selection.rows.isEmpty,
           let line = QuickAccessStatus.line(selectionLost: state.selection.selectionLost, phase: state.phase,
                                             isComplete: state.selection.isComplete) {
            return .status(line)
        }
        guard state.selection.selection != nil else { return .none }
        let actions = state.actions
        // While a command waits on the review card, only the card confirms it.
        return .action(title: actions.primaryTitle, enabled: state.actionTarget != nil && state.commandReview == nil,
                       hint: actions.hint)
    }

    private var hasCard: Bool { state.isPreviewExpanded || state.commandReview != nil }

    /// The preview overlays the stationary band, split for a column beside it or not: opening the column changes what
    /// the card shows, not where it is or how big. A command review stands above the band instead, which moves down
    /// where it needs the room. The transparent host expands to fit the content without animating.
    private func layoutPanel() {
        guard let window, let hosting else { return }
        var band = StripLayout.bandFrame(metrics, in: visibleFrame)
        var preview: NSRect?
        if state.commandReview != nil {
            let placed = StripLayout.previewLayout(band: band, in: visibleFrame)
            band = placed.band
            preview = placed.preview
        } else if state.isPreviewExpanded {
            preview = StripLayout.previewOverlayFrame(band: band, in: visibleFrame)
        }
        // On whole points, which are whole pixels on every screen; AppKit would cut a window's frame to them anyway.
        let panelFrame = StripLayout.panelFrame(band: band, preview: preview, in: visibleFrame)
        let frame = NSIntegralRectWithOptions(panelFrame, .alignAllEdgesNearest)
        let roomBelow = (band.minY - frame.minY).rounded()
        let previewGap = preview.map { $0.minY - band.maxY } ?? StripLayout.previewGap
        let layout = QuickAccessBandView.Layout(metrics: metrics, previewSize: preview?.size, previewGap: previewGap,
                                                roomBelow: roomBelow)
        if hosting.rootView.layout != layout { hosting.rootView = bandView(layout) }
        if window.frame != frame { window.setFrame(frame, display: window.isVisible) }
        let bandInWindow = NSRect(x: StripLayout.sideMargin, y: roomBelow, width: band.width, height: band.height)
        bandFrame = bandInWindow.offsetBy(dx: frame.minX, dy: frame.minY)
        previewFrameInWindow = preview.map { NSRect(
            x: bandInWindow.midX - $0.width / 2, y: bandInWindow.maxY + previewGap, width: $0.width,
            height: $0.height
        ) }
        contentFrames = [bandInWindow] + (previewFrameInWindow.map { [$0] } ?? [])
    }

    private func bandView(_ layout: QuickAccessBandView.Layout) -> QuickAccessBandView {
        QuickAccessBandView(
            layout: layout, state: state, toolbar: toolbar, strip: strip, glow: glow, applicationNames: applicationNames,
            actions: QuickAccessBandView.Actions(previewCommand: { [weak self] in self?.perform($0) },
                                                 confirmCommand: { [weak self] in self?.confirmFromCard() },
                                                 cancelCommandReview: { [weak self] in self?.cancelFromCard() },
                                                 copyText: { [weak self] in self?.copyShownText($0) },
                                                 languageTitleMoved: { [weak self] in self?.languageTitleFrame = $0 },
                                                 engineSubtitleMoved: { [weak self] in self?.engineSubtitleFrame = $0 })
        )
    }

    /// Reads details for the framed clips alone, with pictures cut to the size in pixels of a card's middle, where
    /// they show, and loads more results before the strip runs out. Neither repeats work already done, so the strip
    /// may ask as often as it likes.
    private func loadFramedRows(_ refs: [ContentRef], lastOnScreen: Int) {
        let scale = window?.backingScaleFactor ?? 2
        state.loadDetails(for: refs, frameSize: CGSize(width: metrics.contentSize.width * scale,
                                                       height: metrics.contentSize.height * scale))
        state.loadMoreIfNeeded(visibleRow: lastOnScreen)
    }

    // MARK: Commands

    func perform(_ command: QuickAccessCommand) {
        switch command {
        case .passThrough:
            break
        case .focusResults:
            guard !state.selection.rows.isEmpty else { return }
            window?.makeFirstResponder(strip)
        case .focusSearchField:
            searchReachedByKeyboard = true
            focusSearchField()
        case .cycleFocus(let forward):
            cycleFocus(forward: forward)
        case .move(let offset):
            // At either end nothing happens.
            guard state.moveSelection(by: offset) == .moved else { return }
            // In the same turn as the step, so the frames never lag behind the fingers.
            update()
        case .moveListCursor(let offset):
            listNavigation.moveCursor(by: offset)
        case .chooseListAtCursor:
            chooseList(listNavigation.stopUnderCursor)
        case .openFilterMenu:
            showFilterMenu()
        case .typeIntoSearch:
            typeIntoSearch()
        case .primary:
            // A question in the result column takes Return: its default answer.
            if state.shownQuestion != nil {
                state.answerQuestionByDefault()
                update()
            } else {
                act(.original)
            }
        case .answerQuestion(let send):
            state.answerQuestion(send: send)
            update()
        case .keepAnswer(let keeps):
            state.setKeepsAnswer(keeps)
            update()
        case .plainText:
            act(.plainText)
        case .togglePreview:
            togglePreview()
        case .escape:
            escape()
        case .showTextInImage:
            // Shown and failed, it is tried again; not shown, the column opens on what it shows. A request the provider
            // turned away waits: the library sends nothing, and the column shows why.
            let left = state.textColumn?.offersTryAgain == true ? state.tooSoonToTryAgain(.extractText) : nil
            requesting(left, showing: .text) { state.showTextInImage() }
        case .extractTextWith(let choice):
            // With the provider that turned the request away, it waits; another engine goes.
            requesting(state.tooSoon(.extractText, choosing: choice), showing: .text) {
                state.extractText(with: choice)
            }
        case .closeResultColumn:
            let focus = currentFocus
            state.closeResultColumn()
            update()
            keepFocus(focus)
        case .extractText:
            requesting(state.tooSoonToTryAgain(.extractText), showing: .text) { state.extractText() }
        case .stopTextRecognition:
            state.stopTextRecognition()
        case .toggleKeepLineBreaks:
            preferences.keepsLineBreaks = state.toggleKeepLineBreaks()
        case .copyText:
            copyShownText(nil)
        case .saveTextAsSnippet:
            saveShownText()
        case .showTranslation:
            let left = state.translationColumn?.offersTryAgain == true ? state.tooSoonToTranslate(into: nil) : nil
            requesting(left, showing: .translation) { state.showTranslation() }
        case .translateWith(let choice):
            requesting(state.tooSoon(.translate, choosing: choice), showing: .translation) {
                state.translate(with: choice)
            }
        case .translate(let language):
            // Try Again, or the language that failed, asks for the same request; another language is a new one.
            let language = language.map(Locale.Language.init(identifier:))
            requesting(state.tooSoonToTranslate(into: language), showing: .translation) {
                state.translate(into: language)
            }
        case .stopTranslation:
            state.stopTranslation()
        case .chooseTranslationLanguage:
            openLanguageMenu()
        case .openAISettings:
            onOpenAISettings?()
        case .openAccountPage(let page):
            onOpenAccountPage?(page.url)
        case .downloadLanguages(let pair):
            state.downloadLanguages(pair)
        case .useOnThisMac:
            state.useOnThisMac()
        case .chooseEngine:
            openEngineMenu()
        }
    }

    /// Asks for what a person wants with `change`, which may open `column`. Where the request waits, `left` being how
    /// long is left of the wait its provider asked for after too many requests, the library sends nothing and the
    /// column shows why: a beep, and VoiceOver hears how long is left, with the column's name, once, where it opens.
    private func requesting(_ left: Duration?, showing column: ResultColumn, _ change: () -> Void) {
        let isShown = { (column == .text ? self.state.textColumnRef : self.state.translationColumnRef) != nil }
        let opens = !isShown()
        if let left {
            NSSound.beep()
            if opens { openedOnWait = (column, left) }
        }
        showing(column, change)
        guard let left, !(opens && isShown()) else { return }
        if openedOnWait?.column == column { openedOnWait = nil }
        announce(RetryCountdown.spoken(left))
    }

    /// Does `change`, which may open `column` beside the preview, with the keys staying where they were. VoiceOver
    /// hears a column it opened once, as it has read what it shows.
    private func showing(_ column: ResultColumn, _ change: () -> Void) {
        let shown = { column == .text ? self.state.textColumnRef : self.state.translationColumnRef }
        let focus = currentFocus
        let wasShowing = shown() != nil
        change()
        update()
        keepFocus(focus)
        if !wasShowing, shown() != nil {
            columnToAnnounce = column
            announceOpenedColumn()
        }
    }

    func togglePreview() {
        let wasExpanded = state.isPreviewExpanded
        // Nothing selected means nothing to preview.
        guard wasExpanded || state.selection.selection != nil else { return }
        let focus = currentFocus
        state.togglePreview()
        update()
        keepFocus(focus)
    }

    /// Says the column a person opened, once, as soon as it has read what it shows, named for what makes its text:
    /// read sooner, it could only guess. A column closed meanwhile is said no more.
    private func announceOpenedColumn() {
        guard let column = columnToAnnounce else { return }
        let ref = column == .text ? state.textColumnRef : state.translationColumnRef
        let refused = openedOnWait?.column == column ? openedOnWait?.left : nil
        guard ref != nil else {
            columnToAnnounce = nil
            if refused != nil { openedOnWait = nil }
            return
        }
        let isRead = column == .text ? state.textColumn?.isRead : state.translationColumn?.isRead
        guard isRead == true else { return }
        columnToAnnounce = nil
        if refused != nil { openedOnWait = nil }
        guard isSessionOpen else { return }
        let title = column == .text ? TextColumnWords.spokenTitle(engine: state.textColumnEngine)
            : TranslationColumnWords.spokenTitle(engine: state.translationColumnTitleEngine)
        // Opened on a request that waits, it says how long is left, once: the wait that held the request it opened on,
        // else that of the Try Again it offers beside a failure, while nothing is under way or about to start for it.
        let offersTryAgain = column == .text
            ? state.textColumn?.offersTryAgain == true && !state.canStopTextRecognition
            : state.translationColumn?.offersTryAgain == true && !state.canStopTranslation
        let tryAgain = !offersTryAgain ? nil
            : column == .text ? state.tooSoonToTryAgain(.extractText) : state.tooSoonToTranslate(into: nil)
        announce((refused ?? tryAgain).map { "\(title). \(RetryCountdown.spoken($0))" } ?? title)
    }


    /// A command's review appeared, was replaced or went: the card above the band follows, and VoiceOver reads the
    /// title of one that appears, after the notice of one that replaces a review that no longer applied.
    private func commandReviewChanged() {
        let focus = currentFocus
        update()
        keepFocus(focus)
        guard let review = state.commandReview else { return }
        let title = CommandReviewView.title(for: review)
        announce(review.isRenewal ? "\(CommandReviewView.renewalNotice) \(title)" : title)
    }

    /// The state closed the preview because its clip disappeared.
    private func previewCollapsed() {
        let focus = currentFocus
        update()
        keepFocus(focus)
    }

    /// Tab and ⇧Tab go round the search field, the filters and the strip.
    private func cycleFocus(forward: Bool) {
        switch QuickAccessKeyRouter.focus(after: currentFocus, forward: forward,
                                          hasClips: !state.selection.rows.isEmpty) {
        case .searchField:
            searchReachedByKeyboard = true
            focusSearchField()
        case .lists:
            window?.makeFirstResponder(listNavigation)
        case .filterButton:
            window?.makeFirstResponder(filterButton)
        case .results, .preview:
            window?.makeFirstResponder(strip)
        }
    }

    // MARK: Lists

    /// A segment, a chip or More, by a click or by Space at the cursor. A chip chosen again goes back to all the
    /// snippets; More opens the collections that did not fit.
    private func chooseList(_ stop: QuickAccessListStop) {
        switch stop {
        case .all: switchList(to: .all)
        case .snippets: switchList(to: .snippets)
        case .collection(let id): switchList(to: state.list == .collection(id) ? .snippets : .collection(id))
        case .more: showMoreCollectionsMenu()
        }
    }

    /// Lists `list` and leaves the keys where they are.
    private func switchList(to list: QuickAccessList) {
        guard list != state.list else { return }
        let focus = currentFocus
        state.setList(list)
        update()
        keepFocus(focus)
    }

    /// ⌘[ and ⌘]: the list before or after this one, from All to Snippets and each collection in the sidebar's order.
    /// At either end nothing happens.
    private func stepList(by offset: Int) {
        let order = [QuickAccessList.all, .snippets] + state.collections.map { .collection($0.id) }
        // A collection that could not be read again is no longer in the order; stepping from it goes to Snippets.
        let index = order.firstIndex(of: state.list)
        let target = index.map { order[min(max($0 + offset, 0), order.count - 1)] } ?? .snippets
        guard target != state.list else { return }
        switchList(to: target)
        // With the keys on the lists, the cursor goes with the list, so that Space does not undo the step.
        listNavigation.moveCursor(to: state.list)
    }

    /// ⌘L: the keys go to the lists, the cursor on the list shown.
    private func focusLists() {
        window?.makeFirstResponder(listNavigation)
        listNavigation.moveCursor(to: state.list)
    }

    /// Favorites Only, then All Types and each type, each on or off. Favorites Only needs the index, and is off while
    /// it cannot answer.
    private func showFilterMenu() {
        let menu = NSMenu(title: "Filter")
        menu.autoenablesItems = false
        let favorites = ClosureMenuItem("Favorites Only") { [weak self] in self?.changeFilters { $0.toggleFavoritesOnly() } }
        favorites.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
        favorites.state = state.favoritesOnly ? .on : .off
        if state.indexNotice != nil, !state.favoritesOnly {
            favorites.isEnabled = false
            favorites.toolTip = "Needs the search index"
        }
        menu.addItem(favorites)
        menu.addItem(.separator())
        let all = ClosureMenuItem("All Types") { [weak self] in self?.changeFilters { $0.clearKinds() } }
        all.state = state.kinds.isEmpty ? .on : .off
        menu.addItem(all)
        for kind in ContentKind.filters {
            let item = ClosureMenuItem(kind.filterTitle) { [weak self] in self?.changeFilters { $0.toggleKind(kind) } }
            item.image = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: nil)
            item.state = state.kinds.contains(kind) ? .on : .off
            menu.addItem(item)
        }
        let button = filterButton
        presentToolbarMenu(menu, NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), button)
    }

    /// The collections whose chips did not fit, the one listed checked.
    private func showMoreCollectionsMenu() {
        let hidden = listNavigation.hiddenCollections
        guard !hidden.isEmpty else { return }
        let menu = NSMenu(title: "More Collections")
        menu.autoenablesItems = false
        for collection in hidden {
            let item = ClosureMenuItem(collection.name) { [weak self] in
                self?.switchList(to: .collection(collection.id))
            }
            item.image = ActionMenu.dot(collection.color)
            item.state = state.list == .collection(collection.id) ? .on : .off
            menu.addItem(item)
        }
        let chip = listNavigation.moreChip
        presentToolbarMenu(menu, NSPoint(x: 0, y: chip.isFlipped ? chip.bounds.maxY + 4 : -4), chip)
    }

    /// A change of filter from the menu, which leaves the keys where they are.
    private func changeFilters(_ change: (QuickAccessState) -> Void) {
        let focus = currentFocus
        change(state)
        update()
        keepFocus(focus)
    }

    /// The search's prompt for a list.
    private static func searchPrompt(for list: QuickAccessList, collectionName: String?) -> String {
        switch list {
        case .all: "Search Clips and Snippets"
        case .snippets: "Search Snippets"
        case .collection: "Search “\(collectionName ?? "Collection")”"
        }
    }

    /// Whether this update shows the first page of a list just chosen. Its cards take the last list's place where they
    /// stand, without sliding, fading in over them in 0.15 s; with Reduce Motion they change at once.
    private func showsNewListPage() -> Bool {
        if state.list != listShown {
            listShown = state.list
            awaitsNewListPage = window?.isVisible == true
        }
        guard awaitsNewListPage, state.phase != .loading else { return false }
        awaitsNewListPage = false
        if !reducesMotion() {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.15
            // Core Animation keeps a transition under this key whatever key it is given.
            strip.layer?.add(fade, forKey: kCATransition)
        }
        return true
    }

    /// A click on the folded search or on the open one, or ⌘F: the search opens and its field takes the keys. A field
    /// that has them already keeps its editing as it is: its caret, its Undo and any composition under way.
    private func unfoldSearch() {
        state.unfoldSearch()
        update()
        if currentFocus != .searchField { focusSearchField() }
    }

    /// Something was typed into the field, perhaps while it was folded: the search opens to show it.
    private func searchTyped() {
        guard !state.isSearchExpanded else { return }
        state.unfoldSearch()
        update()
    }

    /// The clear button empties the field, as deleting its text would, and leaves the search open with the keys.
    private func clearSearchText() {
        if currentFocus != .searchField { focusSearchField() }
        guard let editor = searchField.currentEditor() as? NSTextView else { return }
        // Through the editor, so the change is reported as typing is and Undo brings the query back.
        editor.selectAll(nil)
        editor.delete(nil)
    }

    /// A key typed below the search field belongs in it. The field takes the keys, and the key event is posted
    /// again at the front of the queue, so that it reaches the field after the change of focus, once the field's
    /// input context is active and the key can start an input method's composition. Should the key come back
    /// here all the same, it is dropped rather than posted once more.
    private func typeIntoSearch() {
        let event = NSApp.currentEvent
        if let event, let reposted = repostedKey, reposted == (event.timestamp, event.keyCode) {
            repostedKey = nil
            return
        }
        focusSearchField()
        guard let event, event.type == .keyDown, searchField.currentEditor() != nil else { return }
        repostedKey = (event.timestamp, event.keyCode)
        NSApp.postEvent(event, atStart: true)
    }

    // MARK: Focus

    private var currentFocus: QuickAccessFocus? {
        guard let responder = window?.firstResponder else { return nil }
        if responder === strip { return .results }
        if responder === listNavigation { return .lists }
        if responder === filterButton { return .filterButton }
        guard let editor = responder as? NSTextView else { return nil }
        if editor.isFieldEditor { return editor.delegate === searchField ? .searchField : nil }
        // Besides the field's editor, the panel's text views are the preview's: its own text, a review's command, or
        // the text recognized in an image.
        return .preview
    }

    /// The open search is ringed while its field has the keys, and the folded one when they came by the keyboard. A
    /// moment with no view holding the keys, as they pass from one view to another, leaves the ring as it is.
    private func focusChanged() {
        let focus = currentFocus
        if let focus, focus != .searchField { searchReachedByKeyboard = false }
        toolbar.showsSearchFocus = focus == .searchField
        toolbar.ringsFoldedSearch = searchReachedByKeyboard
    }

    /// Restores focus now and again once SwiftUI has applied the new layout. Focus that was in the preview goes
    /// to the strip, or to the search field when there are no clips.
    private func keepFocus(_ focus: QuickAccessFocus?) {
        restoreFocus(focus)
        DispatchQueue.main.async { [weak self] in self?.restoreFocus(focus) }
    }

    private func restoreFocus(_ focus: QuickAccessFocus?) {
        guard let window else { return }
        let rowsShown = !state.selection.rows.isEmpty
        switch focus {
        case .lists?:
            if window.firstResponder !== listNavigation { window.makeFirstResponder(listNavigation) }
        case .filterButton?:
            if window.firstResponder !== filterButton { window.makeFirstResponder(filterButton) }
        case .results? where rowsShown, .preview? where rowsShown, nil where rowsShown:
            if window.firstResponder !== strip { window.makeFirstResponder(strip) }
        default:
            if currentFocus != .searchField { focusSearchField() }
        }
    }

    /// NSTextField selects all of its text when it takes focus; the caret goes to the end instead, so typing
    /// continues the query.
    private func focusSearchField() {
        guard let window, window.makeFirstResponder(searchField), let editor = searchField.currentEditor() else {
            return
        }
        editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
    }

    // MARK: Acting

    /// Return, ⇧Return, a double click and the toolbar's button: the clip selected when the key is pressed, delivered as
    /// the toolbar says (decision 2). The action finishes later. While a command waits on the review card they do
    /// nothing: only ⌘Return and the card's button confirm it.
    ///
    /// A paste waits for Return and keypad Enter to come up, for up to `returnReleaseWait`, and then goes ahead: with
    /// one still down, the paste service copies instead (`.returnHeld`), and the panel stays until the key is up. A
    /// panel closed meanwhile does nothing; one shown again meanwhile has a session of its own, which the paste service
    /// refuses the old action for.
    ///
    /// `guessesReturn` says that the menu choice that asks for the action may have left Return down unseen: the action
    /// takes Return for down (`returnMayBeDown`) until the guess goes, at the latest when the action ends with the
    /// panel still open, as when a review card shows, the clip is refused or the selection has moved on.
    private func act(_ mode: PasteMode, guessesReturn: Bool = false, subject: ActionSubject = .asReturn) {
        guard state.commandReview == nil else { return }
        guard let target = target(for: subject) else {
            // The text beside the image has nothing to take yet; the image is not taken in its place.
            if subject != .clip, state.resultColumnRef != nil { NSSound.beep() }
            return
        }
        if guessesReturn { heldReturnKeys.insert(Self.returnMayBeDown) }
        let delivery = state.preferredDelivery
        Task {
            if delivery == .paste, !heldReturnKeys.isEmpty, await returnKeysComeUp() == nil { return }
            await state.act(on: target, mode: mode, delivery: delivery)
            if guessesReturn, isSessionOpen { forgetGuessedReturn() }
        }
    }

    /// What an action takes: what Return takes now, which is the text beside an image while the preview shows it; the
    /// clip itself, as a double-click on its card or a menu made for the clip offers it; or the text, as a menu made
    /// while it showed offers it, and nothing once it no longer shows.
    private enum ActionSubject { case asReturn, clip, text }

    private func target(for subject: ActionSubject) -> QuickAccessState.CopyTarget? {
        switch subject {
        case .asReturn: state.actionTarget
        case .clip: state.copyTarget
        case .text: state.actionTarget.flatMap { $0.derivedText == nil ? nil : $0 }
        }
    }

    /// A double click on a clip does what Return does with that clip, or ⇧Return with ⇧, once the clip it chose is the
    /// selected one: the state may have refused to select it, and then nothing acts. It takes the clip, not text
    /// shown beside it.
    private func activate(_ row: QuickAccessRow.ID, plainText: Bool) {
        guard state.selection.selectedID == row else { return }
        act(plainText ? .plainText : .original, subject: .clip)
    }

    /// The menu's copy that never pastes: "Copy", or "Copy As-Is" in a terminal's session, as the clip's own actions
    /// name it.
    private func copyOnly() {
        guard let target = state.copyTarget else { return }
        let mode = state.actions(for: target.ref).copyOnlyMode
        Task { await state.act(on: target, mode: mode, delivery: .copy) }
    }

    /// ⌘Return and the card's button confirm the review on the card when they are used, never one that replaced it
    /// meanwhile. A confirmed paste goes once Return is up; with Return held past `returnReleaseWait`, nothing is
    /// confirmed and the card stays, since confirming it as a copy would need a review of its own.
    private func confirmCommand() {
        guard let review = state.commandReview else { return }
        let delivery = review.confirmation.delivery
        Task {
            if delivery == .paste, !heldReturnKeys.isEmpty, await returnKeysComeUp() != true { return }
            guard state.commandReview == review else { return }
            await state.confirmCommand()
        }
    }

    private func cancelCommandReview() {
        state.cancelCommandReview()
    }

    /// The review card's Confirm and Cancel, pressed with the pointer or by VoiceOver. A Return only guessed down
    /// holds them back no longer; ⌘Return still waits for a Return the panel saw go down.
    private func confirmFromCard() {
        forgetGuessedReturn()
        confirmCommand()
    }

    private func cancelFromCard() {
        forgetGuessedReturn()
        cancelCommandReview()
    }

    /// Whether Return and keypad Enter are up within `returnReleaseWait`: true once they are, false when one is still
    /// down then, and nil once the panel has closed meanwhile.
    private func returnKeysComeUp() async -> Bool? {
        let deadline = ContinuousClock.now.advanced(by: Self.returnReleaseWait)
        while !heldReturnKeys.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            guard isSessionOpen else { return nil }
        }
        return heldReturnKeys.isEmpty
    }

    /// Follows Return and keypad Enter going down and coming up while the panel has the keys. Any other event, and any
    /// other key, is left alone; only a key event has a key code to read. Either key coming up also ends a Return that
    /// was only taken for down, and once none is left down, a panel that waits for that after its action closes.
    private func followReturnKey(_ event: NSEvent) {
        guard Self.isReturnOrEnter(event) else { return }
        guard event.type == .keyUp else {
            heldReturnKeys.insert(event.keyCode)
            return
        }
        heldReturnKeys.remove(event.keyCode)
        heldReturnKeys.remove(Self.returnMayBeDown)
        if heldReturnKeys.isEmpty, closingOnceReturnIsUp != nil { close() }
    }

    /// Whether `event` is Return or keypad Enter going down or coming up. Only a key event has a key code to read.
    private static func isReturnOrEnter(_ event: NSEvent) -> Bool {
        [.keyDown, .keyUp].contains(event.type) && [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode))
    }

    /// Return or keypad Enter was only guessed down, and the guess no longer applies: it goes, while keys the panel saw
    /// go down stay. A panel that waits after its action for nothing but the guess closes.
    private func forgetGuessedReturn() {
        guard heldReturnKeys.remove(Self.returnMayBeDown) != nil else { return }
        if heldReturnKeys.isEmpty, closingOnceReturnIsUp != nil { close() }
    }

    /// The toolbar's "⏎ Copy" or "⏎ Paste into …", for the pointer and VoiceOver. A Return only guessed down holds it
    /// back no longer.
    @objc private func copyFromToolbar() {
        forgetGuessedReturn()
        perform(.primary)
    }

    /// Hides the panel for a paste, before ⌘V is posted. The session goes on for the check that follows; the paste's
    /// end closes the panel (decision 11).
    private func hideForPaste() {
        isHiddenForPaste = true
        window?.orderOut(nil)
    }

    /// The action wrote the clipboard: the session ends, and the panel closes and says what happened where the band
    /// was. After ⌘V it says nothing, since the keystroke does not prove that the target pasted. With Return or keypad
    /// Enter still down, the panel stays on screen with the keys until the key comes up (`closingOnceReturnIsUp`).
    private func finish(_ completion: QuickAccessCompletion) {
        let band = bandFrame
        guard !heldReturnKeys.isEmpty, isSessionOpen, window?.isVisible == true else {
            close()
            return showToast(for: completion, centeredOn: band)
        }
        let focus = currentFocus
        endSession()
        closingOnceReturnIsUp = (completion, band)
        // The keys stay with a view that drops the held key's repeats, out of a card that goes with the session.
        restoreFocus(focus)
    }

    private func showToast(for completion: QuickAccessCompletion, centeredOn band: NSRect) {
        guard let message = completion.toastMessage else { return }
        toast.show(message, centeredOn: band, duration: Self.toastDuration(for: completion))
    }

    /// How long the toast stays: 1.2 s for a copy, and 2.5 s for one that says why a paste became a copy. UI tests poll
    /// about once a second, so there every toast stays 4 s.
    static func toastDuration(for completion: QuickAccessCompletion,
                              arguments: [String] = ProcessInfo.processInfo.arguments) -> Duration {
        #if DEBUG
        if arguments.contains("--ui-testing") { return .seconds(4) }
        #endif
        switch completion {
        case .copiedInstead(let fallback) where fallback != .noTarget: return .milliseconds(2_500)
        case .copied, .copiedInstead, .dispatched: return .milliseconds(1_200)
        }
    }

    // MARK: Menus

    /// The ⋯ menu, below its button. Open Library and Settings… close the panel, then open what they name.
    @objc private func showMoreMenu() {
        let menu = NSMenu(title: "More")
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem("Open Library") { [weak self] in
            self?.close()
            self?.onOpenLibrary?()
        })
        menu.addItem(ClosureMenuItem("Settings…") { [weak self] in
            self?.close()
            self?.onOpenSettings?()
        })
        let presented: NSMenu
        if state.selection.executableSelection != nil, state.resultColumn == nil, state.commandReview == nil {
            presented = ActionMenu.toolbarMenu(actions: actionMenu(for: state.selection.selectedID), applicationItems: menu)
        } else {
            presented = menu
        }
        let button = toolbar.moreButton
        presentMoreMenu(presented, NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), button)
    }

    /// ⌥⌘T, or a click on the translation's title: the languages to translate the selected clip into, below that title
    /// while the column shows, and otherwise beside the clip, where ⌘K shows its actions. It shows what is known of
    /// each language now, and reads what isn't for the next time.
    func openLanguageMenu() {
        guard state.offersTranslation, state.commandReview == nil else { return }
        state.readTranslationLanguages()
        let menu = NSMenu(title: "Translate To")
        menu.autoenablesItems = false
        // For the clip it opened for, whatever the list does while it is open.
        let id = state.selection.selectedID
        ActionMenu.addLanguageItems(state.translationLanguageMenu, to: menu) { [weak self] in
            self?.chooseTranslationLanguage($0, for: id)
        }
        if state.translationColumnRef != nil, let frame = languageTitleFrame, let hosting {
            presentLanguageMenu(menu, NSPoint(x: frame.minX, y: frame.maxY + 4), hosting)
            return
        }
        let size = metrics.frameSize
        let centre = NSRect(x: strip.bounds.midX - size.width / 2, y: strip.bounds.midY - size.height / 2,
                            width: size.width, height: size.height)
        presentLanguageMenu(menu, ActionMenu.anchor(beside: strip.selectionAnchorFrame ?? centre, in: strip), strip)
    }

    /// A click on the result column's subtitle: the engines what it shows may be made with, below the subtitle, the one
    /// the clip's requests go to checked. Choosing one makes it again with that engine, for the clip the menu opened
    /// for, as a language chosen from the language menu is.
    func openEngineMenu() {
        guard let column = state.resultColumn, let ref = state.resultColumnRef, state.commandReview == nil,
              let frame = engineSubtitleFrame, let hosting else { return }
        let operation: DerivedTextOperation = column == .text ? .extractText : .translate
        guard state.offersEngineChoice(for: operation) else { return }
        let menu = NSMenu(title: column == .text ? "Extract Text With" : "Translate With")
        menu.autoenablesItems = false
        let id = state.selection.selectedID
        ActionMenu.addEngineItems(state.engineOptions(for: operation),
                                  current: state.currentEngine(for: operation, of: ref), to: menu) { [weak self] in
            guard let self else { return }
            if let id, id != state.selection.selectedID {
                state.select(id)
                update()
                guard state.selection.selectedID == id else { return }
            }
            perform(column == .text ? .extractTextWith($0) : .translateWith($0))
        }
        presentEngineMenu(menu, NSPoint(x: frame.minX, y: frame.maxY + 4), hosting)
    }

    /// A language chosen from a language menu, for the clip the menu opened for: that clip's translation is made in it,
    /// and it is kept as the last used language, which every translation after is made in, in this panel and the next,
    /// unless Settings fixes one. A clip that left the list while the menu was open gets no translation at all, never
    /// another clip's, as with ⌘K's actions.
    private func chooseTranslationLanguage(_ code: String, for id: QuickAccessRow.ID?) {
        if let id, id != state.selection.selectedID {
            state.select(id)
            update()
            guard state.selection.selectedID == id else { return }
        }
        let focus = currentFocus
        let wasShowing = state.translationColumnRef != nil
        // The language that failed for too many requests waits: the library sends nothing, and the column shows why. A
        // beep, and VoiceOver hears how long is left, with the column's name, once, where it opens.
        let left = state.tooSoonToChooseLanguage(code)
        if let left {
            NSSound.beep()
            if !wasShowing { openedOnWait = (.translation, left) }
        }
        if let kept = state.chooseTranslationLanguage(code) { preferences.translationTarget = kept }
        update()
        keepFocus(focus)
        if !wasShowing, state.translationColumnRef != nil {
            columnToAnnounce = .translation
            announceOpenedColumn()
        } else if let left {
            if openedOnWait?.column == .translation { openedOnWait = nil }
            announce(RetryCountdown.spoken(left))
        }
    }

    /// ⌘K: the selected clip's actions, beside it where it rests; with the selection vanished, beside the empty slot
    /// where the newest clip rests as the strip opens, past the divider or, without a frequent wing, at the left dock;
    /// with no clips, beside the middle of the strip.
    func openActions() {
        let size = metrics.frameSize
        let centre = NSRect(x: strip.bounds.midX - size.width / 2, y: strip.bounds.midY - size.height / 2,
                            width: size.width, height: size.height)
        presentActionMenu(actionMenu(for: state.selection.selectedID),
                          ActionMenu.anchor(beside: strip.selectionAnchorFrame ?? centre, in: strip), strip)
    }

    /// The actions for one row: the selected one for ⌘K, the one under the pointer for a right-click, named for its
    /// clip. A row other than the selected one is selected before its action runs, so the action is for the row
    /// clicked; one that left the list while the menu was open gets no action at all, never another row's. A clip
    /// listed in both wings is two rows, and the menu is for the one it was opened on. Only the selected row's menu
    /// offers to undo its save: selecting another row lets that save go.
    private func actionMenu(for id: QuickAccessRow.ID?) -> NSMenu {
        let row = id.flatMap { id in state.selection.rows.first { $0.id == id } }
        let canUndoSave = state.canUndoSave && id == state.selection.selectedID
        // The text beside the selected image, while the preview shows it.
        let isSelected = id != nil && id == state.selection.selectedID
        let showsText = isSelected && state.textColumnRef != nil
        var textInImage = ActionMenu.TextInImage(isOffered: row?.kind == .image && state.canRecognizeText)
        textInImage.engines = ActionMenu.Engines(options: state.engineOptions(for: .extractText),
                                                 current: state.currentEngine(for: .extractText, of: row?.ref),
                                                 destination: state.requestDestination(for: .extractText, of: row))
        let question = state.shownQuestion.map {
            ActionMenu.Question(provider: $0.provider, content: $0.content, sendIsDefault: $0.sendIsDefault,
                                offersDontAskAgain: $0.dontAskAgain != nil, keepsAnswer: state.keepsAnswer)
        }
        if showsText, let column = state.textColumn {
            textInImage.column = ActionMenu.TextInImage.Column(
                canTake: state.actionTarget != nil, hasText: state.textColumnText != nil,
                keepsLineBreaks: state.isKeepLineBreaksOn, canStop: state.canStopTextRecognition,
                canExtract: column == .notStarted || column.offersTryAgain, failed: column.offersTryAgain,
                tooSoon: state.tooSoonToTryAgain(.extractText),
                failureAction: column.failure.flatMap(FailureAction.init),
                question: question)
        }
        // And the translation beside the selected text, or the text in the selected image.
        let showsTranslation = isSelected && state.translationColumnRef != nil
        var translation = ActionMenu.Translation(
            isOffered: row.map { QuickAccessState.isTranslatable($0.kind) } == true && state.canRecognizeText,
            languages: state.translationLanguageMenu(for: row?.ref))
        translation.engines = ActionMenu.Engines(options: state.engineOptions(for: .translate),
                                                 current: state.currentEngine(for: .translate, of: row?.ref),
                                                 destination: state.requestDestination(for: .translate, of: row))
        if isSelected { state.readTranslationLanguages() }
        // Translate To lists its languages again as it opens, with what was read since.
        let rowRef = row?.ref
        translation.currentLanguages = { [weak self] in
            self?.state.translationLanguageMenu(for: rowRef) ?? TranslationLanguageMenu()
        }
        if showsTranslation, let column = state.translationColumn {
            translation.column = ActionMenu.Translation.Column(
                canTake: state.actionTarget != nil, hasText: state.translationColumnText != nil,
                canStop: state.canStopTranslation, canTranslate: column == .notStarted || column.offersTryAgain,
                failed: column.offersTryAgain, tooSoon: state.tooSoonToTranslate(into: nil),
                failureAction: column.failure.flatMap(FailureAction.init), question: question)
        }
        let showsResult = showsText || showsTranslation
        return ActionMenu.make(actions: showsResult ? state.actions : state.actions(for: id?.ref), row: row,
                               canAct: state.selection.executableSelection != nil,
                               isReviewing: state.commandReview != nil,
                               isPreviewExpanded: state.isPreviewExpanded,
                               canUndoSave: canUndoSave, collections: state.collections,
                               canMoveToRecentlyDeleted: state.canMoveToRecentlyDeleted,
                               listedCollection: state.listedCollection(of: row),
                               canUndoMoveToRecentlyDeleted: canUndoMoveToRecentlyDeleted,
                               textInImage: textInImage, translation: translation) { [weak self] command in
            guard let self else { return }
            let returnMayBeDown = followMenuChoice()
            if let id, id != state.selection.selectedID {
                state.select(id)
                update()
                guard state.selection.selectedID == id else { return }
            }
            switch command {
            // What the menu named when it was made: the text or the translation that showed, or the clip.
            case .primary: act(.original, guessesReturn: returnMayBeDown, subject: showsResult ? .text : .clip)
            case .plainText: act(.plainText, guessesReturn: returnMayBeDown, subject: .clip)
            case .copyOnly: copyOnly()
            case .togglePreview: togglePreview()
            case .saveSnippet: saveSelectedClipAsSnippet()
            case .nameSnippet: nameSelectedSnippet()
            case .addToPasteQueue:
                if let target = state.copyTarget {
                    enqueueSelection(target)
                }
            case .saveToCollection(let collection): saveSelected(into: collection)
            case .undoSave: undoSave()
            case .toggleFavorite: toggleFavoriteOfSelected()
            case .showInLibrary: openSelectedInLibraryFromMenu()
            case .newSnippet: newSnippetFromMenu()
            case .enableDirectPaste: enableDirectPaste()
            case .undoMoveToRecentlyDeleted: undoLastMove()
            case .removeFromCollection: removeSelectedFromListedCollection()
            case .moveToRecentlyDeleted: moveSelectedToRecentlyDeleted()
            case .showTextInImage: perform(.showTextInImage)
            case .extractText: perform(.extractText)
            case .copyText: perform(.copyText)
            case .saveTextAsSnippet: perform(.saveTextAsSnippet)
            case .toggleKeepLineBreaks: perform(.toggleKeepLineBreaks)
            case .stopTextRecognition: perform(.stopTextRecognition)
            case .showTranslation: perform(.showTranslation)
            case .translate: perform(.translate(into: nil))
            case .answerQuestion(let send): perform(.answerQuestion(send: send))
            case .keepAnswer(let keeps): perform(.keepAnswer(keeps))
            case .stopTranslation: perform(.stopTranslation)
            case .translateInto(let code): chooseTranslationLanguage(code, for: nil)
            case .openAISettings: perform(.openAISettings)
            case .useOnThisMac: perform(.useOnThisMac)
            case .openAccountPage(let page): perform(.openAccountPage(page))
            case .downloadLanguages(let pair): perform(.downloadLanguages(pair))
            case .extractTextWith(let choice): perform(.extractTextWith(choice))
            case .translateWith(let choice): perform(.translateWith(choice))
            }
        }
    }

    // MARK: Recently Deleted

    /// ⌘⌫ and the actions menu's Move to Recently Deleted. The card leaves the strip at once and the keys stay where
    /// they were, or go to the search field once no card is left. The move joins the panel's undo as it is asked for,
    /// so ⌘Z undoes moves in the order they were asked for, one still under way included; one the library refuses
    /// leaves the undo again.
    private func moveSelectedToRecentlyDeleted() {
        guard let target = state.copyTarget, let moving = state.moveToRecentlyDeleted(target) else { return }
        let focus = currentFocus
        update()
        keepFocus(focus)
        changeCount += 1
        let move = MoveUndo(moving, change: changeCount)
        registerUndo(of: move)
        Task {
            guard await moving.value == nil else { return }
            window?.undoManager?.removeAllActions(withTarget: move)
            undoableMoves.removeAll { $0 === move }
        }
    }

    /// Undo Move to Recently Deleted, on the panel window's undo stack. The search field keeps its typing on an undo stack
    /// of its own, so `undoFromKeyboard` decides which ⌘Z undoes. The undo manager holds its targets weakly, so the panel
    /// keeps the moves until the stack goes with the showing.
    private func registerUndo(of move: MoveUndo) {
        guard let undoManager = window?.undoManager else { return }
        undoableMoves.append(move)
        // A top-level group of its own, so each move is undone by itself however quickly the next key comes. Grouping
        // by event stays off while it is made: on, beginning a group would first open the event's group around it, and
        // the next move would join that one.
        let ownsGroup = undoManager.groupingLevel == 0
        let groupsByEvent = undoManager.groupsByEvent
        if ownsGroup {
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
        }
        undoManager.registerUndo(withTarget: move) { [weak self] move in self?.undo(move) }
        undoManager.setActionName(ActionMenu.moveToRecentlyDeletedName)
        if ownsGroup {
            undoManager.endUndoGrouping()
            undoManager.groupsByEvent = groupsByEvent
        }
    }

    /// Waits for the move, which may still be under way, and puts back what it took.
    private func undo(_ move: MoveUndo) {
        undoableMoves.removeAll { $0 === move }
        Task {
            guard let deletion = await move.moving.value, isSessionOpen,
                  await state.undoMoveToRecentlyDeleted(deletion), isSessionOpen else { return }
            let focus = currentFocus
            update()
            keepFocus(focus)
        }
    }

    /// Whether the panel's last undoable change is a move to Recently Deleted, which the actions menu then offers to
    /// undo.
    private var canUndoMoveToRecentlyDeleted: Bool {
        guard let undoManager = window?.undoManager else { return false }
        return undoManager.canUndo && undoManager.undoActionName == ActionMenu.moveToRecentlyDeletedName
    }

    /// The actions menu's Undo Move to Recently Deleted, and ⌘Z when it means the move: the last move undone.
    private func undoLastMove() {
        guard let undoManager = window?.undoManager, undoManager.canUndo, !undoableMoves.isEmpty else { return }
        undoManager.undo()
    }

    /// ⌘Z. The search field's typing and the moves to Recently Deleted are on two undo stacks, the field's own and the
    /// window's. While nothing has been typed in the field since the last move, or while the keys are away from it,
    /// ⌘Z undoes the move; after typing it undoes the field's edits, as Edit › Undo does, until there are none left, and
    /// then the moves.
    private func undoFromKeyboard() {
        let fieldCanUndo = currentFocus == .searchField && window?.firstResponder?.undoManager?.canUndo == true
        if let move = undoableMoves.last, !fieldCanUndo || move.change > lastTyping {
            undoLastMove()
        } else if fieldCanUndo {
            undoingTyping = true
            NSApp.sendAction(Selector(("undo:")), to: nil, from: self)
            undoingTyping = false
        }
    }

    /// The actions menu's Remove from “Prompts”, in that collection's list. The toolbar says it, and VoiceOver reads it.
    private func removeSelectedFromListedCollection() {
        guard let target = state.copyTarget else { return }
        let focus = currentFocus
        Task {
            await state.removeFromListedCollection(target)
            guard isSessionOpen else { return }
            update()
            keepFocus(focus)
            announceSaveMessage()
        }
    }

    /// ⌘S: the selected clip, or while the preview shows the text beside an image, that text. The toolbar shows what
    /// the save came to, and VoiceOver reads it.
    private func saveSelectedSnippet() {
        guard state.resultColumnRef != nil else { return saveSelectedClipAsSnippet() }
        saveShownText()
    }

    /// Save Text as Snippet, from ⌘S, the preview's bar or the menu: the text beside an image, and never the image in
    /// its place. With no whole text to keep, nothing is kept and nothing is said again.
    private func saveShownText() {
        Task {
            switch await state.saveTextAsSnippet() {
            case .nothingToSave: NSSound.beep()
            case .said(let message): if isSessionOpen { announce(message) }
            case .interrupted: break
            }
        }
    }

    /// The menu's Save as Snippet: the selected clip itself, whatever the preview shows beside it.
    private func saveSelectedClipAsSnippet() {
        guard let target = state.copyTarget else { return }
        Task {
            await state.saveSelection(target)
            announceSaveMessage()
        }
    }

    private func nameSelectedSnippet() {
        guard let target = state.copyTarget else { return }
        let alreadySaved = state.selection.selectedRow?.facet == .memo
            || state.selection.selectedRow?.savedAsMemo == true
        Task { [weak self] in
            guard let self else { return }
            if !alreadySaved { await state.saveSelection(target) }
            guard isSessionOpen else { return }
            let saved = alreadySaved || state.selection.rows.first { $0.ref == target.ref }?.savedAsMemo == true
            guard saved else { announceSaveMessage(); return }
            handOverWhenChoosingReturnIsUp { [weak self] in
                self?.onOpenInLibraryForNaming?(target.ref, true)
            }
        }
    }

    /// Copies the text beside an image, or `part` of it, and keeps the panel open; VoiceOver hears that it copied.
    private func copyShownText(_ part: String?) {
        if state.copyText(part) { announce("Copied") } else { NSSound.beep() }
    }

    /// ⇧⌘M's menu and the actions menu's Save to Collection or Add to Collection: the collection chosen. A collection
    /// that went while the menu was open is saved into by name no more: the state reads the collections again and
    /// says so.
    private func saveSelected(into id: CollectionID) {
        guard let target = state.copyTarget else { return }
        guard let collection = state.collections.first(where: { $0.id == id }) else {
            state.explainCollectionGone()
            return announceSaveMessage()
        }
        Task {
            await state.saveSelection(target, into: collection)
            announceSaveMessage()
        }
    }

    /// ⌘D and the actions menu's Add to Favorites or Remove from Favorites.
    private func toggleFavoriteOfSelected() {
        guard let target = state.copyTarget else { return }
        Task {
            await state.toggleFavoriteSelection(target)
            announceSaveMessage()
        }
    }

    /// ⇧⌘M: the collections, beside the selected card, where the actions menu opens. With none to choose, the toolbar
    /// says what it takes.
    private func showCollectionMenu() {
        guard let row = state.selection.selectedRow, state.selection.executableSelection != nil else { return }
        guard !state.collections.isEmpty else { return state.explainNoCollections() }
        let menu = NSMenu(title: row.facet == .memo ? "Add to Collection" : "Save to Collection")
        menu.autoenablesItems = false
        // The choice is for the card the menu opened beside, as the actions menu's are.
        let id = row.id
        let items = ActionMenu.collectionItems(collections: state.collections, row: row) { [weak self] collection in
            guard let self else { return }
            _ = followMenuChoice()
            if id != state.selection.selectedID {
                state.select(id)
                update()
                guard state.selection.selectedID == id else { return }
            }
            saveSelected(into: collection)
        }
        items.forEach(menu.addItem)
        let size = metrics.frameSize
        let centre = NSRect(x: strip.bounds.midX - size.width / 2, y: strip.bounds.midY - size.height / 2,
                            width: size.width, height: size.height)
        presentActionMenu(menu, ActionMenu.anchor(beside: strip.selectionAnchorFrame ?? centre, in: strip), strip)
    }

    /// The menu's Undo Save as Snippet, which it offers only while the selected clip's save can be undone.
    private func undoSave() {
        Task {
            await state.undoSaveSelection()
            announceSaveMessage()
        }
    }

    /// Reads out what a save or its undo came to, as the toolbar now shows it, while the session that asked is still
    /// open: a closed or reopened panel has nothing to say about it.
    private func announceSaveMessage() {
        guard isSessionOpen, let message = state.saveMessage else { return }
        announce(message)
    }

    private func openSelectedInLibrary() {
        guard let ref = state.copyTarget?.ref else { return }
        onOpenInLibrary?(ref, showsSnippet(of: ref))
    }

    /// Whether Show in Library shows the snippet: for a snippet's card, and for a clip saved as one.
    private func showsSnippet(of ref: ContentRef) -> Bool {
        ref.facet == .memo || state.selection.rows.contains { $0.ref == ref && $0.savedAsMemo }
    }

    /// The collection a new snippet goes into: the one the panel lists, while it is still there.
    private var newSnippetCollection: CollectionID? {
        guard case .collection(let id) = state.list, state.collections.contains(where: { $0.id == id }) else {
            return nil
        }
        return id
    }

    /// A menu item chosen with Return must keep the keys until that Return is up, so its repeats cannot reach the
    /// library editor. The content identity is captured before the wait: moving the strip meanwhile cannot redirect
    /// the action to a different clip.
    private func openSelectedInLibraryFromMenu() {
        guard let ref = state.copyTarget?.ref else { return }
        let showsSnippet = showsSnippet(of: ref)
        handOverWhenChoosingReturnIsUp { [weak self] in self?.onOpenInLibrary?(ref, showsSnippet) }
    }

    private func newSnippetFromMenu() {
        let collection = newSnippetCollection
        handOverWhenChoosingReturnIsUp { [weak self] in self?.onNewSnippet?(collection) }
    }

    /// How the menu item was chosen, as far as Return goes; true when Return may still be down from choosing it.
    /// - With Return or keypad Enter going down, the item acts while the key is still down: the menu took its key-down,
    ///   which the panel notes here, so that what the item does waits for the key to come up as it would for a key
    ///   pressed in the panel. The key-up comes to the panel, which still has the keys.
    /// - With the pointer, or as Return or keypad Enter came up, Return is up: a guess that it was down goes.
    /// - Any other way, or with no event to tell, Return may still be down. An item that pastes then takes it for
    ///   down; Enable Direct Paste… does not, so that VoiceOver can turn direct paste on.
    private func followMenuChoice() -> Bool {
        guard let event = currentEvent() else { return true }
        if Self.isReturnOrEnter(event), event.type == .keyDown {
            followReturnKey(event)
            return false
        }
        guard Self.pointerEvents.contains(event.type) || Self.isReturnOrEnter(event) else { return true }
        forgetGuessedReturn()
        return false
    }

    /// The events that choose a menu item with the pointer.
    private static let pointerEvents: [NSEvent.EventType] = [
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .pressure,
    ]

    /// Enable Direct Paste…: the panel closes, and the app takes it from there. With Return still down, from choosing
    /// the item, the panel first waits for it to come up: held, its repeats would press the alert's default button.
    /// Still down after `returnReleaseWait`, nothing happens. Only a key the panel saw go down holds it back, never one
    /// only guessed down: at worst a held key's repeats press Open System Settings, which is what was asked for.
    private func enableDirectPaste() {
        handOverWhenChoosingReturnIsUp { [weak self] in self?.handOverEnableDirectPaste() }
    }

    /// A Return or keypad Enter the panel actually saw choose a menu item fences a handoff to another interface. A
    /// pointer choice, shortcut, or accessibility action with no observed Return hands over immediately. If the key
    /// stays down past `returnReleaseWait`, the choice lapses; a later key-up cannot revive it.
    private func handOverWhenChoosingReturnIsUp(_ handoff: @escaping @MainActor @Sendable () -> Void) {
        guard heldReturnKeys.contains(where: { $0 != Self.returnMayBeDown }) else { return handoff() }
        Task {
            guard await returnKeysComeUp() == true else { return }
            // A handoff starts on a turn of its own, outside the menu item's action.
            DispatchQueue.main.async(execute: handoff)
        }
    }

    private func handOverEnableDirectPaste() {
        close()
        onEnableDirectPaste?()
    }

    // MARK: Escape

    /// Native controls and embedded previews may consume Escape before the responder chain reaches the panel.
    /// Route it here while preserving input-method and sheet ownership. A held key cannot peel a second layer.
    private func handlePreviewKeyDown(_ event: NSEvent) -> Bool {
        guard event.keyCode == kVK_Escape,
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
              window?.attachedSheet == nil,
              (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        if event.isARepeat { return true }
        guard state.isPreviewExpanded || state.commandReview != nil else { return false }
        escape()
        return true
    }

    /// What Escape has to peel, the same for the search field and for the strip, the preview and the review card.
    private var escapeContext: QuickAccessEscapeContext {
        QuickAccessEscapeContext(hasCommandReview: state.commandReview != nil,
                                 hasQuestion: state.shownQuestion != nil,
                                 hasResultColumn: state.isPreviewSplit,
                                 isPreviewExpanded: state.isPreviewExpanded,
                                 hasFilters: !state.kinds.isEmpty || state.favoritesOnly,
                                 hasList: state.hasList,
                                 isSearchExpanded: state.isSearchExpanded)
    }

    /// Escape from the strip, the filters, the preview or the review card; the search field peels its own layers first.
    /// A panel that waits for Return after its action has nothing left to peel, and closes.
    private func escape() {
        guard closingOnceReturnIsUp == nil else { return close() }
        let context = escapeContext
        let action = QuickAccessEscapePolicy.action(hasMarkedText: false, hasCommandReview: context.hasCommandReview,
                                                    hasQuestion: context.hasQuestion,
                                                    hasResultColumn: context.hasResultColumn,
                                                    isPreviewExpanded: context.isPreviewExpanded,
                                                    hasQuery: !searchField.stringValue.isEmpty,
                                                    hasFilters: context.hasFilters, hasList: context.hasList,
                                                    isSearchExpanded: context.isSearchExpanded)
        switch action {
        case .closePanel:
            close()
        case .clearQuery:
            searchField.stringValue = ""
            applyEscape(action)
        case .cancelComposition, .cancelCommandReview, .cancelQuestion, .closeResultColumn, .collapsePreview,
             .foldSearch:
            applyEscape(action)
        }
    }

    private func applyEscape(_ action: QuickAccessEscapeAction) {
        guard closingOnceReturnIsUp == nil else { return close() }
        switch action {
        case .cancelCommandReview:
            cancelCommandReview()
        case .cancelQuestion:
            perform(.answerQuestion(send: false))
        case .closeResultColumn:
            perform(.closeResultColumn)
        case .collapsePreview:
            togglePreview()
        case .clearQuery:
            state.clearQueryAndFilters()
            update()
        case .foldSearch:
            state.foldSearch()
            update()
        case .cancelComposition, .closePanel:
            break
        }
    }

    /// What `event`'s key types with ⌘, and Shift if it is held, in lower case: the key a ⌘ shortcut is known by, in
    /// the menu bar and in the panel alike. It is not always what the key types alone: the D key types “в” on a
    /// Russian layout and “e” on Dvorak – QWERTY ⌘, and “d” on both with ⌘.
    private static func commandKey(of event: NSEvent) -> String? {
        event.characters(byApplyingModifiers: event.modifierFlags.intersection(.shift).union(.command))?.lowercased()
    }

    /// The keys of the panel's commands with ⌘ alone, as `commandKey(of:)` gives them: ⌘S, ⌘E, ⌘N, ⌘D, ⌘F, ⌘[, ⌘],
    /// ⌘L, ⌘K, ⌘Y, ⌘Z, ⌘T and, while a result shows beside the preview, ⌘C, each run by `handleKeyEquivalent(_:)`.
    private static let ownCommandKeys: Set<String> = ["s", "e", "n", "d", "f", "[", "]", "l", "k", "y", "z", "t", "c"]

    private func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        // A shortcut takes over from a pointer hold just as a key handled by the strip does.
        if event.type == .keyDown { strip.cancelPendingPointerMotion() }
        // Caps Lock, like the keypad's and the function key's flags, is no modifier a shortcut asks for. ⇧⌘M and ⇧⌘T
        // are the shortcuts here with Shift, and ⌥⌘T the one with Option.
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        // The panel knows its commands' keys as the menu bar knows its items' keys, apart from ⌘Return, keypad Enter
        // and ⌘⌫, which it knows by the key, and ⌘.
        let key = Self.commandKey(of: event)
        let isShiftCommandM = modifiers == [.command, .shift] && key == "m"
        let isShiftCommandT = modifiers == [.command, .shift] && key == "t"
        let isOptionCommandT = modifiers == [.command, .option] && key == "t"
        // ⌘. is the text system's key, not the menu bar's: its key bindings know it by what the key types without ⌘,
        // with Shift where "." needs it, and make it Escape if the panel leaves it to text. The panel knows it the same
        // way, after its own commands, as AppKit offers a key to key equivalents before key bindings: on Dvorak –
        // QWERTY ⌘ the key that types "." types "e" with ⌘, and is ⌘E.
        let isCommandPeriod = event.charactersIgnoringModifiers == "."
            && (modifiers == .command || modifiers == [.command, .shift])
            && !(modifiers == .command && Self.ownCommandKeys.contains(key ?? ""))
        guard isSessionOpen,
              modifiers == .command || isShiftCommandM || isShiftCommandT || isOptionCommandT || isCommandPeriod else {
            return false
        }
        // ⌘Return, and ⌘ with keypad Enter, which types no "\r", are known by the key. They confirm the command on the
        // review card, and nothing else: a preview is not a review, and while an input method composes in the search
        // field the key is the composition's.
        if Self.isReturnOrEnter(event) {
            let isComposing = (searchField.currentEditor() as? NSTextView)?.hasMarkedText() == true
            guard state.commandReview != nil, !isComposing else { return false }
            // A key equivalent never reaches the window's own handling, so the key going down is noted here.
            followReturnKey(event)
            // Held down, it has confirmed already: its repeats confirm nothing, such as a review that replaced it.
            guard !event.isARepeat else { return true }
            confirmCommand()
            return true
        }
        let isComposing = (window?.firstResponder as? NSTextView)?.hasMarkedText() == true
        // ⌘⌫ and ⌘Z never go on to the menu bar: its Item › Move to Recently Deleted would act on the library window
        // behind the panel. What the panel leaves to text goes to that text as a key.
        //
        // ⌘⌫, known by the key, moves the selected clip to Recently Deleted. Text in the search field, and a
        // composition, keep it: it deletes to the start of the line there. Pressed again just after it emptied the
        // field, it still means the text, so a query cleared with two presses never takes a clip.
        if Int(event.keyCode) == kVK_Delete, modifiers == .command {
            // Held down, it has acted already: its repeats would take one clip after another.
            guard !event.isARepeat else { return true }
            let focus = currentFocus
            let clearedTextJustNow = lastTextCommandDelete.map { event.timestamp - $0 < Self.textCommandDeleteGrace }
                == true
            if QuickAccessKeyRouter.commandDeleteTakesSelection(focus: focus,
                                                                queryIsEmpty: searchField.stringValue.isEmpty,
                                                                hasMarkedText: isComposing),
               !(focus == .searchField && clearedTextJustNow) {
                lastTextCommandDelete = nil
                moveSelectedToRecentlyDeleted()
            } else {
                lastTextCommandDelete = event.timestamp
                window?.firstResponder?.keyDown(with: event)
            }
            return true
        }
        // ⇧⌘T shows the text in the selected image beside its preview. It never goes on to the menu bar: while an input
        // method composes it does nothing, and held down it has acted already.
        if isShiftCommandT {
            if !isComposing, !event.isARepeat, state.offersTextInImage { perform(.showTextInImage) }
            return true
        }
        // ⌘T shows the translation of the selected text, or of the text in the selected image, beside its preview, in
        // the same way, and ⌥⌘T the menu of languages to translate it into.
        if key == "t", modifiers == .command {
            if !isComposing, !event.isARepeat, state.commandReview == nil, state.offersTranslation {
                perform(.showTranslation)
            }
            return true
        }
        if isOptionCommandT {
            if !isComposing, !event.isARepeat, state.commandReview == nil, state.offersTranslation {
                perform(.chooseTranslationLanguage)
            }
            return true
        }
        // ⌘. stops the recognition beside the preview. While the preview is split, every ⌘. is taken here, so that one
        // pressed just as the recognition ends never becomes Escape. Elsewhere it becomes Escape, once: held down, ⌘.
        // has acted already, as Escape or as Stop, and its repeats peel nothing.
        if isCommandPeriod, !isComposing {
            if event.isARepeat { return true }
            guard state.isPreviewSplit else { return false }
            if state.canStopTextRecognition { perform(.stopTextRecognition) }
            if state.canStopTranslation { perform(.stopTranslation) }
            return true
        }
        // ⌘C while the preview shows the text beside an image copies that text: what is selected in it, or with the
        // keys elsewhere, all of it. A selection in another text, the search field's or a review's command, is that
        // text's to copy, and so is everything while a review shows. The panel stays. Held down, it has copied already.
        if key == "c", modifiers == .command, !isComposing, state.resultColumnRef != nil, state.commandReview == nil {
            if event.isARepeat { return true }
            let responder = window?.firstResponder
            if let text = responder as? GeneratedTextView {
                text.copy(nil)
                return true
            }
            if let other = responder as? NSTextView, other.selectedRange().length > 0 { return false }
            copyShownText(nil)
            return true
        }
        // ⌘Z undoes a move to Recently Deleted or the search field's typing, whichever `undoFromKeyboard` finds; a
        // composition has it as a key.
        if key == "z", modifiers == .command {
            if isComposing { window?.firstResponder?.keyDown(with: event) } else { undoFromKeyboard() }
            return true
        }
        // Library commands must not interrupt composition. Existing panel
        // commands keep their own composition behavior; in particular, Command-F
        // in the active search editor leaves its marked text and caret intact.
        // A list does not change under a composition either.
        if ["s", "e", "n", "[", "]", "l", "d"].contains(key) || isShiftCommandM,
           (window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return true }
        // Held down, ⌘S, ⌘E, ⌘N, ⌘L, ⌘D and ⇧⌘M have acted already: their repeats are taken and do nothing, as ⌘Y's
        // are; a held ⌘D would turn the favorite mark over and back. A save
        // again would find the clip already in Snippets and let the first save's undo go. ⌘[ and ⌘] step on while held,
        // as the arrows do.
        if ["s", "e", "n", "l", "d"].contains(key) || isShiftCommandM, event.isARepeat { return true }
        if isShiftCommandM {
            showCollectionMenu()
            return true
        }
        switch key {
        case "s":
            saveSelectedSnippet()
            return true
        case "e":
            openSelectedInLibrary()
            return true
        case "n":
            onNewSnippet?(newSnippetCollection)
            return true
        case "d":
            toggleFavoriteOfSelected()
            return true
        case "f":
            unfoldSearch()
            return true
        case "[":
            stepList(by: -1)
            return true
        case "]":
            stepList(by: 1)
            return true
        case "l":
            focusLists()
            return true
        case "k":
            openActions()
            return true
        case "y":
            // Held down, ⌘Y has acted already: its repeats are taken and do nothing.
            guard !event.isARepeat else { return true }
            togglePreview()
            return true
        default:
            return false
        }
    }

    // MARK: Menu bar keys

    /// The menu bar's library keys, each with the modifiers held for it, in the menu bar's order and spelled as the
    /// menu bar spells them. Their items have no target of their own: unless something in the panel takes the action,
    /// it goes to the main window, which is the library window behind the panel while the panel has the keys, and with
    /// no library window open, New Snippet and Search Library… open one. The panel has commands of its own for some of
    /// these keys.
    private static let libraryKeys: [(key: String, modifiers: NSEvent.ModifierFlags)] = [
        // File: New Snippet, New Collection… and Save.
        ("n", .command), ("n", [.command, .shift]), ("s", .command),
        // Edit: Find in Note…, Search Library… and Copy Entire Item.
        ("f", .command), ("f", [.command, .shift]),
        // View: Show Sidebar, Show Inspector, Previous List, Next List and Choose List….
        ("s", [.control, .command]), ("i", [.control, .command]), ("[", .command), ("]", .command), ("l", .command),
        // Item: Add to Favorites, Add to Collection…, Extract Text, Translate and Move to Recently Deleted, ⌘⌫, which
        // types a backspace with ⌘.
        ("d", .command), ("m", [.command, .shift]), ("t", [.command, .shift]), ("t", .command), ("\u{8}", .command),
    ]

    /// Edit's Cut, Copy, Paste and Select All, by their keys with ⌘. Their items have no target either: each goes to
    /// the first responder in the panel that takes it, and otherwise ends at the panel's window, off.
    private static let textActions: [String: Selector] = [
        "x": #selector(NSText.cut(_:)), "c": #selector(NSText.copy(_:)), "v": #selector(NSText.paste(_:)),
        "a": #selector(NSText.selectAll(_:)),
    ]

    /// Keeps a key equivalent from the menu bar, once neither the panel's commands nor its views have taken it, and
    /// says whether it did. It knows the key as the menu bar and the panel's commands do, by `commandKey(of:)`.
    /// - The library's keys stop here and do nothing. While an input method composes, its text gets them, as keys.
    /// - Cut, Copy, Paste and Select All go on while something in the panel takes them, as the search field's text and
    ///   the preview's do, and stop here while the strip, the lists or the filter button have the keys.
    /// - ⌥⌘W is Close All, which AppKit adds to the Window menu: it would close the library window too, so it closes
    ///   only the panel, as ⌘W does.
    /// - The menu bar's other keys go on, as none of them acts on the library: Settings… and Quit are the app's, the
    ///   panel's window takes Close, Undo and Redo, and the app the keys AppKit adds for dictation and Emoji & Symbols.
    ///   So do keys the menu bar has no item for, such as ⌘← in the search field.
    ///
    /// Not known here: shortcuts a person gives the menu bar's items in System Settings, and any the menu bar moves to
    /// another key for a keyboard layout. The menu bar finds those items off while the panel has the keys: the
    /// library's (`NSWindow.isQuickAccess`), and the text commands that nothing in the panel takes.
    private func keepFromMenuBar(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = Self.commandKey(of: event)
        if modifiers == [.command, .option], key == "w" {
            window?.performClose(nil)
            return true
        }
        if modifiers == .command, let action = key.flatMap({ Self.textActions[$0] }) { return !panelTakes(action) }
        guard Self.libraryKeys.contains(where: { $0.key == key && $0.modifiers == modifiers }) else { return false }
        if let text = window?.firstResponder as? NSTextView, text.hasMarkedText() { text.keyDown(with: event) }
        return true
    }

    /// Whether a responder in the panel takes `action`, from the one with the keys through the panel's window to this
    /// controller: the menu bar's item would send it there. Otherwise it ends at the panel's window, off.
    private func panelTakes(_ action: Selector) -> Bool {
        var responder = window?.firstResponder
        while let current = responder {
            if current.responds(to: action) { return true }
            responder = current.nextResponder
        }
        return false
    }
}

/// One move to Recently Deleted on the panel's undo stack: its undo waits for the move, and undoes it if it went.
@MainActor
private final class MoveUndo {
    let moving: Task<QuickAccessDeletion?, Never>
    /// The panel's change count as the move was asked for.
    let change: Int

    init(_ moving: Task<QuickAccessDeletion?, Never>, change: Int) {
        self.moving = moving
        self.change = change
    }
}

extension NSWindow {
    /// Whether this is quick access's panel, or a sheet over it such as the file-access sheet. While the key window is,
    /// the library's menu commands stay off. The panel never becomes the main window, so a command that nothing in
    /// quick access takes goes on to the library window behind it, or, with the library closed, to the app, which
    /// opens the library.
    var isQuickAccess: Bool {
        self is QuickAccessPanel || sheetParent?.isQuickAccess == true
    }
}

/// A menu item that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() { handler() }
}

private final class QuickAccessPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    /// A key equivalent that neither `onKeyEquivalent` nor the panel's views took, before AppKit offers it to the
    /// menu bar.
    var onUnclaimedKeyEquivalent: ((NSEvent) -> Bool)?
    /// Every key going down or coming up in the panel, before the panel handles it.
    var onKeyEvent: ((NSEvent) -> Void)?
    /// Called whenever the keys move from one view to another.
    var onFirstResponderChange: (() -> Void)?
    /// Whether a point in the window lies outside what the panel shows, in the room left for the band's shadow.
    var isOutsideContent: ((NSPoint) -> Bool)?
    /// A click beside the band; whether it was handled. One that isn't goes to AppKit.
    var onClickOutside: (() -> Bool)?
    var onContentMouseDown: ((NSPoint) -> Bool)?
    var onPreviewKeyDown: ((NSEvent) -> Bool)?

    // A borderless window cannot become key unless it says so.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    /// A borderless panel has no close button, which `performClose` otherwise needs; closing goes through the
    /// delegate as it would.
    override func performClose(_ sender: Any?) {
        if delegate?.windowShouldClose?(self) ?? true { close() }
    }

    /// Close All, which AppKit adds to the Window menu, closes only the panel, as ⌥⌘W does. The app would otherwise
    /// take it and close the library window behind the panel too.
    @objc func closeAll(_ sender: Any?) {
        performClose(sender)
    }

    /// ⌘W reaches `performClose` through the Window menu's Close, which NSWindow disables for a window without a
    /// close button; ⌘W would then only beep.
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(performClose(_:)) || menuItem.action == #selector(closeAll(_:))
            || super.validateMenuItem(menuItem)
    }

    /// Text that cannot be edited, selected or searched, where the menu bar's text commands end when nothing in the
    /// panel takes them, so the menu bar shows them off. AppKit would otherwise send them on to the main window, which
    /// is the library window behind the panel, and paste or find in the snippet open there. Text in the panel, such as
    /// the search field's and the preview's, takes them before they get here.
    private let inertText: NSTextView = {
        let text = NSTextView(frame: .zero)
        text.isEditable = false
        text.isSelectable = false
        text.usesFindBar = false
        text.usesFindPanel = false
        return text
    }()

    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        inertText.responds(to: action) ? inertText : super.supplementalTarget(forAction: action, sender: sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        onKeyEquivalent?(event) == true || super.performKeyEquivalent(with: event)
            || onUnclaimedKeyEquivalent?(event) == true
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let made = super.makeFirstResponder(responder)
        onFirstResponderChange?()
        return made
    }

    /// The window reaches well beyond the band, for its shadow, and the shadow is not quite transparent, so clicks
    /// there come to the panel. Such a click is a click beside the panel, and closes it as one would.
    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type),
           onContentMouseDown?(event.locationInWindow) == true { return }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type),
           isOutsideContent?(event.locationInWindow) == true, onClickOutside?() == true {
            return
        }
        if event.type == .keyDown || event.type == .keyUp { onKeyEvent?(event) }
        if event.type == .keyDown, onPreviewKeyDown?(event) == true { return }
        super.sendEvent(event)
    }
}
