import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class LibraryWindowController: NSWindowController {
    private static let defaultSize = NSSize(width: 1120, height: 740)
    private static let minimumSize = NSSize(width: 840, height: 560)
    let commands: LibraryWindowCommands
    private let session: CaptureSession
    private let setActivationPolicy: (NSApplication.ActivationPolicy) -> Void
    var shouldRestoreAccessory: () -> Bool
    private var closesAfterPreparation = false
    private var closePreparationTask: Task<Void, Never>?
    private var isOpen = false

    /// `preferences` are quick access's, which Settings edits.
    init(
        session: CaptureSession,
        preferences: QuickAccessPreferences? = nil,
        autosaveName: String? = "KeeptideLibraryWindow",
        setActivationPolicy: @escaping (NSApplication.ActivationPolicy) -> Void = { NSApp.setActivationPolicy($0) },
        shouldRestoreAccessory: @escaping () -> Bool = { true }
    ) {
        let commands = LibraryWindowCommands()
        self.commands = commands
        self.session = session
        self.setActivationPolicy = setActivationPolicy
        self.shouldRestoreAccessory = shouldRestoreAccessory
        let window = LibraryWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = WorkflowText.value("Keeptide Library", "Keeptide 资料库")
        window.identifier = NSUserInterfaceItemIdentifier("KeeptideLibraryWindow")
        window.setAccessibilityIdentifier("KeeptideLibraryWindow")
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.onCancel = { [weak commands] in commands?.cancelResultColumn(isCommandPeriod: $0) ?? false }
        window.onCommandReturn = { [weak commands] in commands?.answerResultQuestionByDefault(isRepeat: $0) ?? false }
        window.onFirstResponderChange = { LiveTextEditMenu.shared.refresh() }
        LibraryTranslateToMenu.shared.commands = commands
        LibraryTranslateToMenu.shared.isLibraryInFront = { [weak window] in
            window?.isKeyWindow == true || window?.isMainWindow == true
        }
        for lister in [LibraryEngineMenu.extractText, LibraryEngineMenu.translate] {
            lister.commands = commands
            lister.isLibraryInFront = { [weak window] in window?.isKeyWindow == true || window?.isMainWindow == true }
        }
        // The subtitle's menu of engines opens where the column says, in the view it gives.
        commands.showEngineMenu = { engines, title, view, point, choose in
            Self.engineMenu(title, engines, choose: choose).popUp(positioning: nil, at: point, in: view)
        }
        // The language menu opens where the column says, in the view it gives.
        commands.showLanguageMenu = { languages, view, point, choose in
            let menu = NSMenu(title: "Translate To")
            menu.autoenablesItems = false
            ActionMenu.addLanguageItems(languages, to: menu, choose: choose)
            menu.popUp(positioning: nil, at: point, in: view)
        }
        // What the library says to VoiceOver, it says from its own window, and only while the window shows.
        commands.announce = { [weak window] words in
            guard let window, window.isVisible else { return }
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: words,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
        // The title stays the app's; the subtitle names the list, as a document window names its document. The view
        // reports the list as soon as it exists, which can be while its content is made, so this comes first.
        commands.showListTitle = { [weak window] subtitle in window?.subtitle = subtitle }
        window.contentViewController = WindowContentController(
            rootView: LibraryView(session: session, commands: commands, preferences: preferences),
            size: Self.defaultSize,
            sceneBridgingOptions: .toolbars
        )
        window.setContentSize(Self.defaultSize)
        window.contentMinSize = Self.minimumSize
        window.standardWindowButton(.closeButton)?.setAccessibilityIdentifier("Close Library")
        window.center()
        if let autosaveName { window.setFrameAutosaveName(autosaveName) }
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        guard let window else { return }
        if !isOpen {
            isOpen = true
            setActivationPolicy(.regular)
        }
        session.libraryWorkspace?.resumeAfterCloseCancellation()
        commands.noteShown()
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
    }

    @objc func newDocument(_ sender: Any?) { commands.requestNewSnippet() }
    @objc func newCollection(_ sender: Any?) { commands.requestNewCollection() }
    @objc func toggleLibrarySidebar(_ sender: Any?) { commands.requestSidebarToggle() }
    @objc func selectPreviousList(_ sender: Any?) { commands.requestListMove(-1) }
    @objc func selectNextList(_ sender: Any?) { commands.requestListMove(1) }
    @objc func saveDocument(_ sender: Any?) { commands.saveRequest += 1 }
    @objc func copyEntireItem(_ sender: Any?) { commands.copyRequest += 1 }
    /// ⇧⌘F, and ⌘F outside the editor. Presenting the search focuses its field once; when it is already open and
    /// the keyboard went elsewhere, SwiftUI leaves the keyboard there, so the field is focused directly.
    @objc func searchLibrary(_ sender: Any?) {
        // While an input method composes, the key would commit the composition and move the keyboard mid-word.
        if let text = window?.firstResponder as? NSTextView, text.hasMarkedText() { return }
        commands.requestSearch()
        if commands.searchIsPresented { focusSearchField() }
    }

    /// ⌘F (Find in Note…) reaches the window only when the editor is not in front, as with the list or the sidebar:
    /// there it searches the library. The editor's text view answers it first, with its find bar.
    @objc func performFindPanelAction(_ sender: Any?) {
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSControl)?.tag
        guard tag == Int(NSFindPanelAction.showFindPanel.rawValue) else { return }
        searchLibrary(sender)
    }

    @objc func undoCollectionChange(_ sender: Any?) {
        Task { _ = await session.libraryWorkspace?.undoCollectionChange() }
    }

    @objc func undoSaveAsSnippet(_ sender: Any?) {
        Task { _ = try? await session.libraryWorkspace?.undoNewSave() }
    }

    // MARK: Item menu

    /// The types Item › Type lists, in its order; a menu item's tag is its index.
    static let snippetKinds: [MemoKind] = [.plainText, .prompt, .code, .markdown, .promptTemplate]

    @objc func toggleFavorite(_ sender: Any?) { commands.requestFavorite() }
    @objc func showLinkedItem(_ sender: Any?) { commands.requestShowLinked() }
    @objc func moveToRecentlyDeleted(_ sender: Any?) { commands.requestDelete() }
    /// Not `toggleInspector:`: SwiftUI's split view controller, in the editor's responder chain, takes that one first.
    @objc func toggleLibraryInspector(_ sender: Any?) { commands.requestInspectorToggle() }
    @objc func recoverDeletedItem(_ sender: Any?) { commands.requestRecover() }
    @objc func deleteDeletedItemPermanently(_ sender: Any?) { commands.requestPermanentDelete() }

    @objc func setSnippetKind(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag, Self.snippetKinds.indices.contains(tag) else { return }
        commands.requestKind(Self.snippetKinds[tag])
    }

    @objc func removeFromCollection(_ sender: Any?) { commands.requestRemoveFromCollection() }
    @objc func extractText(_ sender: Any?) { commands.requestExtractText() }
    @objc func translateItem(_ sender: Any?) { commands.requestTranslation(into: nil) }
    /// The result column's subtitle's menu: the engines its text may be made with, the one its requests go to checked
    /// and one a request can't reach off, saying why, as the With menus list them.
    static func engineMenu(_ title: String, _ engines: ActionMenu.Engines,
                           choose: @escaping (EngineChoice) -> Void) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        ActionMenu.addEngineItems(engines.options, current: engines.current, to: menu, choose: choose)
        return menu
    }

    /// Extract Text With and Translate With: their submenus list the engines to choose for the selected item's request.
    /// The items themselves send nothing; their actions are how the menu asks whether they show.
    @objc func chooseTextEngine(_ sender: Any?) {}
    @objc func chooseTranslationEngine(_ sender: Any?) {}
    @objc func copyResultText(_ sender: Any?) { commands.requestCopyResultText() }
    /// The result column's question, answered from the Item menu: Send, or Don't Send, as Escape does. ⌘Return, which
    /// answers as the column's default button does, is the window's.
    @objc func sendResultRequest(_ sender: Any?) { commands.answerResultQuestion(true) }
    @objc func cancelResultRequest(_ sender: Any?) { commands.answerResultQuestion(false) }
    /// Turns the question's "Don't ask again" over from what it is.
    @objc func toggleKeepResultAnswer(_ sender: Any?) {
        guard let question = commands.resultColumnQuestion() else { return }
        commands.keepResultAnswer(!question.keepsAnswer)
    }
    @objc func saveResultTextAsSnippet(_ sender: Any?) { commands.requestSaveResultText() }

    /// ⇧⌘M: the collection menu, under the open item's title; a keyboard has no toolbar button to open it from.
    @objc func chooseCollection(_ sender: Any?) {
        guard let content = window?.contentView else { return }
        let menu = makeCollectionMenu()
        let titles: Set<String?> = ["Untitled Snippet", "Clipboard Item"]
        if let title = Self.views(NSTextField.self, in: content).first(where: { titles.contains($0.placeholderString) }) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: title.isFlipped ? title.bounds.maxY + 4 : -4), in: title)
        } else {
            menu.popUp(positioning: nil, at: NSPoint(x: content.bounds.midX, y: content.bounds.midY), in: content)
        }
    }

    /// The same rows as the toolbar's collection menu: the collections, checked where all of the selection is, and
    /// New Collection….
    func makeCollectionMenu() -> NSMenu {
        let menu = NSMenu(title: commands.itemContext.selection.collectionTitle)
        for entry in commands.itemContext.collectionEntries {
            guard !entry.isSeparator else {
                menu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: entry.title, action: #selector(chooseCollectionItem(_:)), keyEquivalent: "")
            // The rows share one action; their own identifiers tell them apart for assistive apps.
            item.identifier = NSUserInterfaceItemIdentifier("CollectionMenu-\(entry.id)")
            item.target = self
            item.representedObject = entry
            item.state = entry.isChecked ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func chooseCollectionItem(_ item: NSMenuItem) {
        guard let entry = item.representedObject as? CollectionMenuEntry else { return }
        commands.requestCollection(entry.collectionID, creating: entry.isNewCollection)
    }

    private static func views<View: NSView>(_ type: View.Type, in root: NSView) -> [View] {
        ((root as? View).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    /// The toolbar's search field: the one search field outside the window's content, where the editor's find bar
    /// has its own.
    private func focusSearchField() {
        guard let window, let frame = window.contentView?.superview else { return }
        var queue = frame.subviews.filter { $0 !== window.contentView }
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let field = view as? NSSearchField {
                if (window.firstResponder as? NSTextView)?.delegate !== field { window.makeFirstResponder(field) }
                return
            }
            queue += view.subviews
        }
    }
    @objc func exportLibrary(_ sender: Any?) { commands.exportLibraryRequest &+= 1 }
    @objc func exportSelected(_ sender: Any?) { commands.exportSelectedRequest &+= 1 }

    /// Puts the keyboard on the lists: the sidebar while it shows; otherwise a menu of the lists opens under the
    /// toolbar's scope menu, as clicking it would.
    @objc func chooseList(_ sender: Any?) {
        if commands.sidebarIsVisible {
            commands.requestSidebarFocus()
        } else if let anchor = listMenuAnchor() {
            let below = anchor.isFlipped ? anchor.bounds.maxY + 4 : -4
            makeListMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: below), in: anchor)
        }
    }

    /// The toolbar's scope menu, there only while the sidebar is hidden. SwiftUI's accessibility identifiers do
    /// not reach the toolbar items AppKit holds. Its help does on some systems; otherwise the scope menu is the
    /// item right after the system's sidebar button, which keeps its identifier.
    func listMenuAnchor(byHelp: Bool = true) -> NSView? {
        guard !commands.sidebarIsVisible, let items = window?.toolbar?.items else { return nil }
        if byHelp, let helped = items.first(where: { $0.toolTip == LibrarySidebar.chooseListHelp })?.view {
            return helped
        }
        guard let toggle = items.first(where: { $0.itemIdentifier.rawValue.hasSuffix("toggleSidebar") })?.view,
              toggle.window != nil else { return nil }
        let toggleEnd = toggle.convert(toggle.bounds, to: nil).maxX
        return items.compactMap(\.view)
            .filter { $0 !== toggle && $0.window != nil && $0.convert($0.bounds, to: nil).minX >= toggleEnd - 1 }
            .min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
    }

    /// The lists the toolbar's scope menu shows, in its order and sections, the list shown checked.
    func makeListMenu() -> NSMenu {
        let menu = NSMenu(title: "Choose List")
        for (index, section) in commands.listSections.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for list in section {
                let item = NSMenuItem(title: list.title, action: #selector(chooseListItem(_:)), keyEquivalent: "")
                item.target = self
                item.image = NSImage(systemSymbolName: list.symbolName, accessibilityDescription: nil)
                item.identifier = NSUserInterfaceItemIdentifier(LibrarySidebar.menuIdentifier(for: list.scope))
                item.representedObject = list.scope
                item.state = list.scope == commands.listScope ? .on : .off
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let create = NSMenuItem(title: "New Collection…", action: #selector(newCollection(_:)), keyEquivalent: "")
        create.target = self
        create.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        menu.addItem(create)
        return menu
    }

    @objc private func chooseListItem(_ item: NSMenuItem) {
        guard let scope = item.representedObject as? LibraryScope else { return }
        commands.requestList(scope)
    }

    /// Shows `ref` in the list it is in, selected: a clip in Recent Clips, a snippet in its collection or All Snippets.
    /// With `showsSnippet`, a clip saved as a snippet shows as that snippet.
    func open(_ ref: ContentRef, showsSnippet: Bool = false, focusTitle: Bool = false) {
        commands.openRequest = LibraryOpenRequest(
            ref: ref,
            showsSnippet: showsSnippet,
            focusTitle: focusTitle,
            generation: (commands.openRequest?.generation ?? 0) + 1
        )
    }

    /// Starts a new snippet from quick access, in the list `scope` puts it (§6.2 of the redesign: a collection keeps
    /// it, any other list puts it in Unfiled and shows All Snippets).
    func newSnippet(in scope: LibraryScope) {
        commands.requestNewSnippet(in: scope)
    }
}

extension LibraryWindowController: NSMenuItemValidation {
    /// While quick access, or a sheet over it, has the keys, the library's commands stay off, their titles still
    /// following the library. The panel never becomes the main window, so the library window stays the main one behind
    /// it, and a command that nothing in quick access takes comes here. The panel stops the menu bar's keys for these
    /// commands itself, but not a shortcut given to one in System Settings, a key the menu bar moves for a keyboard
    /// layout, or a key pressed in the file-access sheet. Text commands, Find in Note… among them, go to the text with
    /// the library's keys instead; the panel keeps those that nothing in it takes, though not from the file-access
    /// sheet, whose responder chain leaves the panel out.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let isEnabled = validateCommand(menuItem)
        return isEnabled && NSApp.keyWindow?.isQuickAccess != true
    }

    /// The answers to the question the result column asks before a request goes to a cloud model, shown only while it
    /// asks: Send to the provider, Don't Send, and "Don't ask again" checked as the column shows it, where it offers
    /// one. They are off while an input method composes, and while a sheet over the window has the keys.
    private func validateAnswer(_ menuItem: NSMenuItem) -> Bool {
        let question = commands.itemContext.resultColumnIsOpen ? commands.resultColumnQuestion() : nil
        let isKeep = menuItem.action == #selector(toggleKeepResultAnswer(_:))
        menuItem.isHidden = question == nil || isKeep && question?.offersDontAskAgain != true
        guard let question, !menuItem.isHidden else { return false }
        let provider = question.provider.displayName
        switch menuItem.action {
        case #selector(sendResultRequest(_:)):
            menuItem.title = "Send to \(provider)"
        case #selector(cancelResultRequest(_:)):
            menuItem.title = QuestionWords.dontSend
        default:
            menuItem.title = "Don't Ask Again for \(question.content == .text ? "Text" : "Images") Sent to \(provider)"
            menuItem.state = question.keepsAnswer ? .on : .off
        }
        // Off while an input method composes, as Extract Text and Translate are, and while a sheet over the window, as
        // New Collection's, has the keys: a shortcut given to an answer in System Settings › App Shortcuts mustn't
        // answer for a key meant for either.
        if let text = window?.firstResponder as? NSTextView, text.hasMarkedText() { return false }
        if window?.attachedSheet != nil { return false }
        return true
    }

    private func validateCommand(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(selectPreviousList(_:)), #selector(selectNextList(_:)), #selector(chooseList(_:)):
            // ⌘[ and ⌘] indent in the body editor, and are off while an input method composes.
            if let text = window?.firstResponder as? NSTextView, !text.isFieldEditor || text.hasMarkedText() {
                return false
            }
            if menuItem.action == #selector(selectPreviousList(_:)) { return commands.canMoveList(-1) }
            if menuItem.action == #selector(selectNextList(_:)) { return commands.canMoveList(1) }
            return true
        case #selector(toggleLibrarySidebar(_:)):
            menuItem.title = commands.sidebarIsVisible ? "Hide Sidebar" : "Show Sidebar"
            return true
        case #selector(newCollection(_:)):
            return session.libraryWorkspace != nil
        case #selector(undoCollectionChange(_:)):
            return session.libraryWorkspace?.canUndoCollectionChange == true
        case #selector(undoSaveAsSnippet(_:)):
            return session.libraryWorkspace?.canUndoNewSave == true
        case #selector(saveDocument(_:)):
            menuItem.title = session.libraryWorkspace?.editor?.isReadOnly == true ? "Save as Snippet" : "Save"
            return session.libraryWorkspace != nil
        case #selector(toggleLibraryInspector(_:)):
            menuItem.title = commands.itemContext.inspectorIsPresented ? "Hide Inspector" : "Show Inspector"
            return true
        case #selector(toggleFavorite(_:)):
            let selection = commands.itemContext.selection
            menuItem.title = selection.favoriteTitle
            return selection.canFavorite && !selection.refs.isEmpty
        case #selector(chooseCollection(_:)):
            let selection = commands.itemContext.selection
            menuItem.title = selection.collectionTitle + "…"
            return !selection.refs.isEmpty
        case #selector(removeFromCollection(_:)):
            let collection = commands.itemContext.removableCollection
            menuItem.isHidden = collection == nil
            menuItem.title = collection.map { "Remove from “\($0.name)”" } ?? "Remove from Collection"
            return collection != nil && !commands.itemContext.selection.refs.isEmpty
        case #selector(setSnippetKind(_:)):
            let kind = commands.itemContext.selection.kind
            menuItem.state = kind != nil && Self.snippetKinds.firstIndex(of: kind!) == menuItem.tag ? .on : .off
            return kind != nil
        case #selector(showLinkedItem(_:)):
            let selection = commands.itemContext.selection
            menuItem.title = selection.linkedTitle
            return selection.linked != nil
        case #selector(recoverDeletedItem(_:)):
            return commands.itemContext.deleted?.canRestore == true
        case #selector(deleteDeletedItemPermanently(_:)):
            return commands.itemContext.deleted != nil
        case #selector(extractText(_:)), #selector(translateItem(_:)):
            // Where it can act, named for the cloud models a request would go to, saying why it can't go where it can't.
            let isTranslate = menuItem.action == #selector(translateItem(_:))
            let canAct = isTranslate ? commands.itemContext.canTranslate : commands.itemContext.canExtractText
            let engines = canAct ? commands.engineMenuForSelection(isTranslate ? .translate : .extractText) : nil
            let destination = engines?.destination ?? RequestDestination()
            menuItem.title = ActionMenu.title(isTranslate ? "Translate" : "Extract Text", sendingTo: destination)
            menuItem.toolTip = destination.unavailable
            // Off while an input method composes: ⇧⌘T and ⌘T then do nothing.
            if let text = window?.firstResponder as? NSTextView, text.hasMarkedText() { return false }
            return canAct
        case #selector(chooseTextEngine(_:)), #selector(chooseTranslationEngine(_:)):
            // Shown where an engine other than this Mac's may be chosen; off as Extract Text and Translate are.
            let isTranslate = menuItem.action == #selector(chooseTranslationEngine(_:))
            let engines = commands.engineMenuForSelection(isTranslate ? .translate : .extractText)
            menuItem.isHidden = engines?.offersChoice != true
            if menuItem.isHidden { return false }
            if let text = window?.firstResponder as? NSTextView, text.hasMarkedText() { return false }
            return isTranslate ? commands.itemContext.canTranslate : commands.itemContext.canExtractText
        case #selector(copyResultText(_:)), #selector(saveResultTextAsSnippet(_:)):
            let name = commands.resultColumnName()
            menuItem.title = menuItem.action == #selector(copyResultText(_:)) ? "Copy \(name)" : "Save \(name) as Snippet"
            return commands.itemContext.resultColumnIsOpen && commands.resultColumnHasText()
        case #selector(sendResultRequest(_:)), #selector(cancelResultRequest(_:)),
             #selector(toggleKeepResultAnswer(_:)):
            return validateAnswer(menuItem)
        case #selector(moveToRecentlyDeleted(_:)):
            // In the editor ⌘⌫ deletes to the start of the line; items move only from the list or the sidebar.
            guard window?.firstResponder is NSTableView else { return false }
            let selection = commands.itemContext.selection
            return selection.canDelete && !selection.refs.isEmpty
        default:
            break
        }
        if menuItem.action == #selector(exportSelected(_:)) {
            return session.exportCoordinator?.canStart == true
                && !commands.isRecentlyDeleted
                && !commands.selectedExportRefs.isEmpty
        }
        if menuItem.action == #selector(exportLibrary(_:)) {
            return session.exportCoordinator?.canStart == true && !commands.isRecentlyDeleted
        }
        return true
    }
}

extension LibraryWindowController: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closesAfterPreparation {
            closesAfterPreparation = false
            return true
        }
        guard let workspace = session.libraryWorkspace else { return true }
        guard closePreparationTask == nil else { return false }
        closePreparationTask = Task { @MainActor [weak self, weak sender] in
            guard let self, let sender else { return }
            let mayClose = await workspace.prepareToClose()
            closePreparationTask = nil
            guard mayClose else { return }
            closesAfterPreparation = true
            sender.performClose(nil)
        }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let workspace = session.libraryWorkspace else { return }
        Task { _ = try? await workspace.focusLost() }
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        commands.requestCloseResultColumn()
        if shouldRestoreAccessory() { setActivationPolicy(.accessory) }
    }
}

@MainActor @Observable
final class LibraryWindowCommands {
    private(set) var newSnippetRequest = 0
    private(set) var newCollectionRequest = 0
    private(set) var sidebarToggleRequest = 0
    private(set) var previousListRequest = 0
    private(set) var nextListRequest = 0
    private(set) var sidebarFocusRequest = 0
    private(set) var listRequest: LibraryListRequest?
    var saveRequest = 0
    var copyRequest = 0
    var exportLibraryRequest = 0
    var exportSelectedRequest = 0
    private(set) var searchRequest = 0
    private(set) var favoriteRequest = 0
    private(set) var collectionRequest: LibraryCollectionRequest?
    private(set) var kindRequest: LibraryKindRequest?
    private(set) var showLinkedRequest = 0
    private(set) var deleteRequest = 0
    private(set) var removeFromCollectionRequest = 0
    private(set) var inspectorToggleRequest = 0
    private(set) var recoverRequest = 0
    private(set) var permanentDeleteRequest = 0
    private(set) var extractTextRequest = 0
    private(set) var closeResultColumnRequest = 0
    private(set) var stopResultColumnRequest = 0
    private(set) var copyResultTextRequest = 0
    private(set) var saveResultTextRequest = 0
    /// Whether the result column beside the detail shows a whole text; the view sets it, and the menus ask it.
    @ObservationIgnored var resultColumnHasText: @MainActor () -> Bool = { false }
    /// What the result column calls its result, "Text" or "Translation", for the menus; the view sets it.
    @ObservationIgnored var resultColumnName: @MainActor () -> String = { "Text" }
    /// The question the result column asks before a request goes to a cloud model; nil while it asks nothing.
    @ObservationIgnored var resultColumnQuestion: @MainActor () -> ActionMenu.Question? = { nil }
    /// Answers the column's question: sends the request, or doesn't.
    @ObservationIgnored var answerResultQuestion: @MainActor (_ send: Bool) -> Void = { _ in }
    /// Turns the question's "Don't ask again" on or off.
    @ObservationIgnored var keepResultAnswer: @MainActor (_ keeps: Bool) -> Void = { _ in }
    /// The languages to translate the selected item into, as Item › Translate To lists them; the view sets it.
    @ObservationIgnored var languageMenuForSelection: @MainActor () -> TranslationLanguageMenu? = { nil }
    /// What Item › Extract Text With and Translate With offer for the selected item, and where Extract Text and
    /// Translate send it; a With menu shows only where there is more than this Mac's. The view sets it.
    @ObservationIgnored var engineMenuForSelection: @MainActor (DerivedTextOperation) -> ActionMenu.Engines? = { _ in nil }
    /// Extract Text With and Translate With: the selected item's text or translation, made with the engine chosen.
    private(set) var engineRequest: LibraryEngineRequest?
    /// Opens the menu of engines, titled as given, at a point in a view, and hands the engine chosen to `choose`; the
    /// window controller sets it.
    @ObservationIgnored var showEngineMenu: @MainActor (ActionMenu.Engines, String, NSView, NSPoint,
                                                        @escaping (EngineChoice) -> Void) -> Void = { _, _, _, _, _ in }
    /// Opens the menu of languages to translate into at a point in a view, and hands the code chosen to `choose`; the
    /// window controller sets it.
    @ObservationIgnored var showLanguageMenu: @MainActor (TranslationLanguageMenu, NSView, NSPoint,
                                                          @escaping (String) -> Void) -> Void = { _, _, _, _ in }
    /// Item › Translate and Translate To: the selected item's translation, into the language with `code` where one is
    /// chosen.
    private(set) var translationRequest: LibraryTranslationRequest?
    /// Counts the times the window showed: the languages are read again each time.
    private(set) var shownGeneration = 0
    /// Says something to VoiceOver from the library's window; the window controller sets it.
    @ObservationIgnored var announce: @MainActor (String) -> Void = { _ in }
    private(set) var focusGeneration = 0
    private(set) var newSnippetFocusGeneration = 0
    /// Whether the search is open, as the view last reported it.
    @ObservationIgnored private(set) var searchIsPresented = false
    var openRequest: LibraryOpenRequest?
    private(set) var selectedExportRefs: [ContentRef] = []
    private(set) var isRecentlyDeleted = false
    /// The list shown, the collections listed and whether the sidebar shows, as the view last reported them; menu
    /// validation reads them, so changes are not observed.
    @ObservationIgnored private(set) var listScope: LibraryScope = .recentClips
    @ObservationIgnored private(set) var listSections = LibrarySidebar.sections(collections: [])
    @ObservationIgnored private(set) var sidebarIsVisible = true
    /// What the selection allows and whether the inspector shows, as the view last reported them, for the menus.
    @ObservationIgnored private(set) var itemContext = LibraryItemContext()
    /// Shows the chosen list's subtitle as the view words it; the window controller sets it to write the window's
    /// subtitle.
    @ObservationIgnored var showListTitle: @MainActor (String) -> Void = { _ in }

    /// The list a new snippet was asked for from outside the library, such as quick access; nil when the library's own
    /// list decides. It is read with the request it came with.
    @ObservationIgnored private(set) var newSnippetScope: LibraryScope?

    /// ⌘N and ⇧⌘F each take a newer focus generation; a new snippet's body asks for the keyboard only while its
    /// generation is current, so whichever came last keeps it.
    func requestNewSnippet(in scope: LibraryScope? = nil) {
        focusGeneration &+= 1
        newSnippetFocusGeneration = focusGeneration
        newSnippetScope = scope
        newSnippetRequest &+= 1
    }

    func requestTitleFocus(for ref: ContentRef) {
        openRequest = LibraryOpenRequest(
            ref: ref, showsSnippet: true, focusTitle: true,
            generation: (openRequest?.generation ?? 0) + 1
        )
    }

    func requestSearch() {
        focusGeneration &+= 1
        searchRequest &+= 1
    }

    func updateSearchPresented(_ presented: Bool) {
        searchIsPresented = presented
    }

    func requestNewCollection() {
        newCollectionRequest &+= 1
    }

    func requestSidebarToggle() {
        sidebarToggleRequest &+= 1
    }

    /// ⌘[ (-1) or ⌘] (1).
    func requestListMove(_ offset: Int) {
        if offset < 0 { previousListRequest &+= 1 } else { nextListRequest &+= 1 }
    }

    func canMoveList(_ offset: Int) -> Bool {
        let collections = listSections.joined().compactMap(\.scope.collectionID)
        return LibrarySidebar.scope(offset, from: listScope, collections: collections) != nil
    }

    func requestSidebarFocus() {
        sidebarFocusRequest &+= 1
    }

    /// A list chosen from the menu ⌘L opens.
    func requestList(_ scope: LibraryScope) {
        listRequest = LibraryListRequest(scope: scope, generation: (listRequest?.generation ?? 0) + 1)
    }

    func updateListContext(scope: LibraryScope, sections: [[LibrarySidebar.ListEntry]], sidebarIsVisible: Bool) {
        listScope = scope
        listSections = sections
        self.sidebarIsVisible = sidebarIsVisible
    }

    func requestFavorite() { favoriteRequest &+= 1 }
    func requestShowLinked() { showLinkedRequest &+= 1 }
    func requestDelete() { deleteRequest &+= 1 }
    func requestRemoveFromCollection() { removeFromCollectionRequest &+= 1 }
    func requestInspectorToggle() { inspectorToggleRequest &+= 1 }
    func requestRecover() { recoverRequest &+= 1 }
    /// Delete Permanently… asks first; the view holds the question.
    func requestPermanentDelete() { permanentDeleteRequest &+= 1 }
    func requestExtractText() { extractTextRequest &+= 1 }

    /// Escape closes the result column beside the detail while one shows, and ⌘. stops its recognition, never closing
    /// it, so that one pressed just as the recognition ends isn't taken as Escape. While the column asks before a
    /// request goes to a cloud model, Escape answers Don't Send first. Returns whether the column took it.
    func cancelResultColumn(isCommandPeriod: Bool) -> Bool {
        guard itemContext.resultColumnIsOpen else { return false }
        if isCommandPeriod {
            stopResultColumnRequest &+= 1
        } else if resultColumnQuestion() != nil {
            answerResultQuestion(false)
        } else {
            closeResultColumnRequest &+= 1
        }
        return true
    }

    func requestCloseResultColumn() { closeResultColumnRequest &+= 1 }
    /// ⌘Return while the result column asks: answers as its default button does, sending unless the text looks like it
    /// holds a credential. Held down, it has answered already: its repeats answer nothing more, not even a question
    /// asked meanwhile. Returns whether the column took it.
    func answerResultQuestionByDefault(isRepeat: Bool = false) -> Bool {
        guard itemContext.resultColumnIsOpen else { return false }
        if isRepeat { return true }
        guard let question = resultColumnQuestion() else { return false }
        answerResultQuestion(question.sendIsDefault)
        return true
    }
    func noteShown() { shownGeneration &+= 1 }

    func requestTranslation(into code: String?) {
        translationRequest = LibraryTranslationRequest(code: code, generation: (translationRequest?.generation ?? 0) + 1)
    }
    /// `item` is the one selected as the With menu listed its engines: the request is for it alone.
    func requestEngine(_ choice: EngineChoice, for operation: DerivedTextOperation, item: ItemID?) {
        engineRequest = LibraryEngineRequest(operation: operation, choice: choice, item: item,
                                             generation: (engineRequest?.generation ?? 0) + 1)
    }
    func requestCopyResultText() { copyResultTextRequest &+= 1 }
    func requestSaveResultText() { saveResultTextRequest &+= 1 }

    /// A row chosen from the collection menu ⇧⌘M opens: a collection to add the selection to, or take it out of, or
    /// a new collection (`collectionID` nil).
    func requestCollection(_ collectionID: CollectionID?, creating: Bool = false) {
        collectionRequest = LibraryCollectionRequest(
            collectionID: collectionID, createsCollection: creating,
            generation: (collectionRequest?.generation ?? 0) + 1
        )
    }

    func requestKind(_ kind: MemoKind) {
        kindRequest = LibraryKindRequest(kind: kind, generation: (kindRequest?.generation ?? 0) + 1)
    }

    func updateItemContext(_ context: LibraryItemContext) {
        itemContext = context
    }

    func updateExportContext(refs: [ContentRef], isRecentlyDeleted: Bool) {
        selectedExportRefs = refs
        self.isRecentlyDeleted = isRecentlyDeleted
    }
}

/// What the menus need of the library's selection.
struct LibraryItemContext: Equatable {
    var selection = LibrarySelectionState()
    /// The collection menu's rows for the selection.
    var collectionEntries: [CollectionMenuEntry] = []
    /// The collection being browsed, while the selection has a snippet in it: Item › Remove from “Prompts”.
    var removableCollection: CollectionValue?
    var inspectorIsPresented = false
    var isRecentlyDeleted = false
    /// The deleted facet selected in Recently Deleted.
    var deleted: TrashFacetSnapshot?
    /// Whether the text in the open image can be extracted: one readable image, in a library that recognizes text.
    var canExtractText = false
    /// Whether the selected item can be translated: one readable text or image, in a library that translates.
    var canTranslate = false
    /// Whether the detail shows a result column beside the item: Escape closes it.
    var resultColumnIsOpen = false
}

/// The library's window, where Escape closes the result column beside the detail while one shows, and ⌘. stops its
/// recognition without closing it. NSWindow takes them itself otherwise, and they never reach the window's
/// controller. ⌘C while an image's Live Text has the keys copies what is selected in it through Keeptide, or beeps with
/// nothing selected.
final class LibraryWindow: NSWindow {
    /// Takes Escape, or ⌘. when `isCommandPeriod`, for the result column; returns whether it took it.
    var onCancel: ((_ isCommandPeriod: Bool) -> Bool)?
    /// Takes ⌘Return, or a repeat of it when `isRepeat`, for the result column while it asks before a request goes to a
    /// cloud model; returns whether it took it.
    var onCommandReturn: ((_ isRepeat: Bool) -> Bool)?
    /// Says that the window's first responder changed, as the Edit menu's Copy follows where Copy would go.
    var onFirstResponderChange: (() -> Void)?

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let made = super.makeFirstResponder(responder)
        onFirstResponderChange?()
        NotificationCenter.default.post(name: LiveTextKeys.firstResponderDidChange, object: self)
        return made
    }

    /// The window has key equivalents before its views and the menu bar: ⌘C sent to it while an image's Live Text has
    /// the keys is taken here, so that it never reaches VisionKit, which writes the pasteboard itself. The image copies
    /// what is selected in it through Keeptide, or beeps with nothing selected. Held down, it has acted already.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.window === self, LiveTextKeys.isCopy(event), let source = LiveTextKeys.source(in: self) {
            if !event.isARepeat { source.copyLiveTextSelection() }
            return true
        }
        // ⌘Return answers the result column's question here, and nowhere else: no item in the menu bar has it. An input
        // method keeps it while it composes.
        if event.window === self, Self.isCommandReturn(event), (firstResponder as? NSTextView)?.hasMarkedText() != true,
           onCommandReturn?(event.isARepeat) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// ⌘Return, or ⌘Enter on a keypad, with no other modifier.
    private static func isCommandReturn(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return modifiers == .command
            && (event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter))
    }

    override func cancelOperation(_ sender: Any?) {
        let key = Self.cancelKey(NSApp.currentEvent)
        // Held down, it has acted already: its repeats close nothing more, and never leave full screen.
        if key.isRepeat { return }
        if onCancel?(key.isCommandPeriod) == true { return }
        super.cancelOperation(sender)
    }

    /// Which key asked to cancel: ⌘., or ⇧⌘. where the keyboard needs Shift for the full stop, else Escape; and
    /// whether it is held down.
    static func cancelKey(_ event: NSEvent?) -> (isCommandPeriod: Bool, isRepeat: Bool) {
        guard let event, event.type == .keyDown else { return (false, false) }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isCommandPeriod = event.charactersIgnoringModifiers == "." && modifiers.subtracting(.shift) == .command
        return (isCommandPeriod, event.isARepeat)
    }
}

struct LibraryTranslationRequest: Equatable {
    /// The language chosen, by its code; nil for the one translations are made in.
    let code: String?
    let generation: Int
}

/// Lists the languages to translate the selected item into as Item › Translate To opens, as the language menu does.
@MainActor
final class LibraryTranslateToMenu: NSObject, NSMenuDelegate {
    static let shared = LibraryTranslateToMenu()
    /// The library window's commands; the window controller sets them.
    weak var commands: LibraryWindowCommands?
    /// Whether the library window is in front, key or main; the window controller sets it.
    var isLibraryInFront: @MainActor () -> Bool = { false }

    /// No language has a key equivalent: AppKit needn't list them as it looks for one.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent,
                              target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        guard isLibraryInFront(), let commands, commands.itemContext.canTranslate,
              let languages = commands.languageMenuForSelection(),
              !languages.preferred.isEmpty || !languages.others.isEmpty else {
            let none = NSMenuItem(title: "No Item to Translate", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        ActionMenu.addLanguageItems(languages, to: menu) { [weak commands] in commands?.requestTranslation(into: $0) }
    }
}

struct LibraryEngineRequest: Equatable {
    let operation: DerivedTextOperation
    let choice: EngineChoice
    /// The item selected as the menu listed the engines; one selected since doesn't get the request.
    let item: ItemID?
    let generation: Int

    /// Whether the request is for the item `selection` holds: the one selected as the menu listed the engines.
    func isFor(_ selection: LibrarySelectionState) -> Bool {
        selection.refs.first?.itemID == item
    }
}

/// Lists the engines to choose for the selected item's text or translation as Item › Extract Text With or Translate
/// With opens, as quick access's With menus do.
@MainActor
final class LibraryEngineMenu: NSObject, NSMenuDelegate {
    static let extractText = LibraryEngineMenu(.extractText)
    static let translate = LibraryEngineMenu(.translate)
    let operation: DerivedTextOperation
    /// The library window's commands; the window controller sets them.
    weak var commands: LibraryWindowCommands?
    /// Whether the library window is in front, key or main; the window controller sets it.
    var isLibraryInFront: @MainActor () -> Bool = { false }

    init(_ operation: DerivedTextOperation) {
        self.operation = operation
    }

    /// No engine has a key equivalent: AppKit needn't list them as it looks for one.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent,
                              target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        // Nothing to choose for an item that can't be made, nor where only this Mac is offered.
        guard isLibraryInFront(), let commands,
              operation == .translate ? commands.itemContext.canTranslate : commands.itemContext.canExtractText,
              let engines = commands.engineMenuForSelection(operation), engines.offersChoice else {
            let none = NSMenuItem(title: operation == .translate ? "No Item to Translate" : "No Image to Read",
                                  action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        let operation = operation
        let item = commands.itemContext.selection.refs.first?.itemID
        let prefix = operation == .translate ? "ItemMenu-TranslateWith" : "ItemMenu-ExtractTextWith"
        ActionMenu.addEngineItems(engines.options, current: engines.current, to: menu, identifierPrefix: prefix) {
            [weak commands] in commands?.requestEngine($0, for: operation, item: item)
        }
    }
}

struct LibraryCollectionRequest: Equatable {
    let collectionID: CollectionID?
    let createsCollection: Bool
    let generation: Int
}

struct LibraryKindRequest: Equatable {
    let kind: MemoKind
    let generation: Int
}

struct LibraryListRequest: Equatable {
    let scope: LibraryScope
    let generation: Int
}

struct LibraryOpenRequest: Equatable {
    let ref: ContentRef
    /// A clip saved as a snippet shows as the snippet.
    var showsSnippet = false
    var focusTitle = false
    let generation: Int
}
