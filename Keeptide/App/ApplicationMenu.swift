import AppKit

@MainActor
enum ApplicationMenuBuilder {
    static func makeMainMenu(applicationName: String) -> NSMenu {
        let mainMenu = NSMenu()

        let applicationMenu = NSMenu(title: applicationName)
        applicationMenu.addItem(
            item(
                title: "About \(applicationName)",
                action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                target: NSApplication.shared
            )
        )
        applicationMenu.addItem(.separator())
        // No target: the responder chain ends at the application delegate, which opens the window.
        applicationMenu.addItem(
            item(
                title: "Settings…",
                action: #selector(AppDelegate.showSettings(_:)),
                keyEquivalent: ","
            )
        )
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(
            item(
                title: "Quit \(applicationName)",
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q",
                target: NSApplication.shared
            )
        )
        mainMenu.addItem(menuItem(title: applicationName, submenu: applicationMenu))

        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item(title: "New Snippet", action: #selector(LibraryWindowController.newDocument(_:)), keyEquivalent: "n"))
        fileMenu.addItem(item(title: "New Collection…", action: #selector(LibraryWindowController.newCollection(_:)), keyEquivalent: "n", modifierMask: [.shift, .command]))
        fileMenu.addItem(item(title: "Save", action: #selector(LibraryWindowController.saveDocument(_:)), keyEquivalent: "s"))
        fileMenu.addItem(.separator())
        fileMenu.addItem(item(title: "Export Library…", action: #selector(AppDelegate.exportLibrary(_:))))
        fileMenu.addItem(item(title: "Export Selected…", action: #selector(LibraryWindowController.exportSelected(_:))))
        mainMenu.addItem(menuItem(title: "File", submenu: fileMenu))

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(item(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(
            item(
                title: "Redo",
                action: Selector(("redo:")),
                keyEquivalent: "z",
                modifierMask: [.command, .shift]
            )
        )
        // Collection and favorite changes are undone here, apart from Undo: ⌘Z belongs to the text being edited.
        editMenu.addItem(item(title: "Undo Collection Change", action: #selector(LibraryWindowController.undoCollectionChange(_:))))
        let undoSave = item(title: "Undo Save as Snippet", action: #selector(LibraryWindowController.undoSaveAsSnippet(_:)))
        undoSave.identifier = NSUserInterfaceItemIdentifier("LibraryUndoNewSave")
        editMenu.addItem(undoSave)
        editMenu.addItem(.separator())
        editMenu.addItem(item(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        // Live Text brings Copy up to date, so that text selected in an image is copied through Keeptide.
        editMenu.addItem(item(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c",
                              identifier: LiveTextEditMenu.copyIdentifier.rawValue))
        editMenu.addItem(item(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(item(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenu.addItem(.separator())
        let find = item(title: "Find in Note…", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
        find.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        editMenu.addItem(find)
        editMenu.addItem(item(title: "Search Library…", action: #selector(LibraryWindowController.searchLibrary(_:)), keyEquivalent: "f", modifierMask: [.command, .shift]))
        editMenu.addItem(item(title: "Copy Entire Item", action: #selector(LibraryWindowController.copyEntireItem(_:))))
        editMenu.delegate = LiveTextEditMenu.shared
        LiveTextEditMenu.shared.editMenu = editMenu
        mainMenu.addItem(menuItem(title: "Edit", submenu: editMenu))

        // The library's own sidebar and list commands; validation names Show or Hide Sidebar.
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(item(title: "Show Sidebar", action: #selector(LibraryWindowController.toggleLibrarySidebar(_:)), keyEquivalent: "s", modifierMask: [.control, .command]))
        viewMenu.addItem(item(title: "Show Inspector", action: #selector(LibraryWindowController.toggleLibraryInspector(_:)), keyEquivalent: "i", modifierMask: [.control, .command]))
        viewMenu.addItem(.separator())
        viewMenu.addItem(item(title: "Previous List", action: #selector(LibraryWindowController.selectPreviousList(_:)), keyEquivalent: "["))
        viewMenu.addItem(item(title: "Next List", action: #selector(LibraryWindowController.selectNextList(_:)), keyEquivalent: "]"))
        viewMenu.addItem(item(title: "Choose List…", action: #selector(LibraryWindowController.chooseList(_:)), keyEquivalent: "l"))
        mainMenu.addItem(menuItem(title: "View", submenu: viewMenu))

        // The selected items' commands; validation names them for the selection.
        let itemMenu = NSMenu(title: "Item")
        itemMenu.addItem(item(title: "Add to Favorites", action: #selector(LibraryWindowController.toggleFavorite(_:)), keyEquivalent: "d", identifier: "ItemMenu-Favorite"))
        itemMenu.addItem(item(title: "Add to Collection…", action: #selector(LibraryWindowController.chooseCollection(_:)), keyEquivalent: "m", modifierMask: [.shift, .command], identifier: "ItemMenu-Collection"))
        // Shown only while a collection is browsed and the selection is in it; ⌫ in the list does the same.
        itemMenu.addItem(item(title: "Remove from Collection", action: #selector(LibraryWindowController.removeFromCollection(_:)), identifier: "ItemMenu-RemoveFromCollection"))
        let typeMenu = NSMenu(title: "Type")
        for (index, title) in ["Text", "Prompt", "Code", "Markdown", "Prompt Template"].enumerated() {
            let kind = item(title: title, action: #selector(LibraryWindowController.setSnippetKind(_:)))
            kind.tag = index
            kind.identifier = NSUserInterfaceItemIdentifier("SnippetKind-\(title)")
            typeMenu.addItem(kind)
        }
        itemMenu.addItem(menuItem(title: "Type", submenu: typeMenu))
        // What this Mac makes of the item: the text in an image, beside it in the detail.
        itemMenu.addItem(.separator())
        itemMenu.addItem(item(title: "Extract Text", action: #selector(LibraryWindowController.extractText(_:)), keyEquivalent: "t", modifierMask: [.shift, .command], identifier: "ItemMenu-ExtractText"))
        itemMenu.addItem(engineMenu(title: "Extract Text With", action: #selector(LibraryWindowController.chooseTextEngine(_:)), lister: LibraryEngineMenu.extractText, identifier: "ItemMenu-ExtractTextWith"))
        itemMenu.addItem(item(title: "Translate", action: #selector(LibraryWindowController.translateItem(_:)), keyEquivalent: "t", identifier: "ItemMenu-Translate"))
        itemMenu.addItem(engineMenu(title: "Translate With", action: #selector(LibraryWindowController.chooseTranslationEngine(_:)), lister: LibraryEngineMenu.translate, identifier: "ItemMenu-TranslateWith"))
        let translateTo = menuItem(title: "Translate To", submenu: NSMenu(title: "Translate To"))
        translateTo.submenu?.delegate = LibraryTranslateToMenu.shared
        translateTo.identifier = NSUserInterfaceItemIdentifier("ItemMenu-TranslateTo")
        itemMenu.addItem(translateTo)
        // What the result column's buttons do, for the keyboard too; named for the result it shows.
        itemMenu.addItem(item(title: "Copy Text", action: #selector(LibraryWindowController.copyResultText(_:)), identifier: "ItemMenu-CopyResultText"))
        itemMenu.addItem(item(title: "Save Text as Snippet", action: #selector(LibraryWindowController.saveResultTextAsSnippet(_:)), identifier: "ItemMenu-SaveResultText"))
        // While the column asks before a request goes to a cloud model: its answers, for menu navigation and VoiceOver.
        // They have no key. ⌘Return, the default answer's, is the library window's to take: on an answer it would be
        // chosen from whichever window has the keys, and on one that is off, the menu bar would take it from them all.
        itemMenu.addItem(item(title: "Send", action: #selector(LibraryWindowController.sendResultRequest(_:)), identifier: "ItemMenu-SendResultRequest"))
        itemMenu.addItem(item(title: QuestionWords.dontSend, action: #selector(LibraryWindowController.cancelResultRequest(_:)), identifier: "ItemMenu-DontSendResultRequest"))
        itemMenu.addItem(item(title: "Don't Ask Again", action: #selector(LibraryWindowController.toggleKeepResultAnswer(_:)), identifier: "ItemMenu-DontAskAgain"))
        itemMenu.addItem(.separator())
        itemMenu.addItem(item(title: "Show Snippet", action: #selector(LibraryWindowController.showLinkedItem(_:)), identifier: "ItemMenu-ShowLinked"))
        itemMenu.addItem(.separator())
        itemMenu.addItem(item(title: "Move to Recently Deleted", action: #selector(LibraryWindowController.moveToRecentlyDeleted(_:)), keyEquivalent: "\u{8}", identifier: "ItemMenu-MoveToRecentlyDeleted"))
        // Recently Deleted's own commands, for the deleted facet selected there.
        itemMenu.addItem(item(title: "Recover", action: #selector(LibraryWindowController.recoverDeletedItem(_:)), identifier: "ItemMenu-Recover"))
        itemMenu.addItem(item(title: "Delete Permanently…", action: #selector(LibraryWindowController.deleteDeletedItemPermanently(_:)), identifier: "ItemMenu-DeletePermanently"))
        mainMenu.addItem(menuItem(title: "Item", submenu: itemMenu))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(
            item(
                title: "Close",
                action: #selector(NSWindow.performClose(_:)),
                keyEquivalent: "w"
            )
        )
        mainMenu.addItem(menuItem(title: "Window", submenu: windowMenu))

        return mainMenu
    }

    private static func menuItem(title: String, submenu: NSMenu) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menuItem.submenu = submenu
        return menuItem
    }

    /// Extract Text With or Translate With: `lister` lists its engines as it opens. Its `action` sends nothing, as an item
    /// with a submenu, but is how the menu asks the library whether the item shows: AppKit keeps an action set on such an
    /// item, finds the library for it through the responder chain, and validates it there.
    private static func engineMenu(title: String, action: Selector, lister: LibraryEngineMenu,
                                   identifier: String) -> NSMenuItem {
        let engines = menuItem(title: title, submenu: NSMenu(title: title))
        engines.submenu?.delegate = lister
        engines.action = action
        engines.identifier = NSUserInterfaceItemIdentifier(identifier)
        // Until the library says what may be chosen, there is nothing to choose.
        engines.isHidden = true
        return engines
    }

    /// `identifier` names an item whose title a context menu repeats, so assistive apps and UI tests can tell the
    /// two apart.
    private static func item(
        title: String,
        action: Selector,
        keyEquivalent: String = "",
        modifierMask: NSEvent.ModifierFlags = .command,
        target: AnyObject? = nil,
        identifier: String? = nil
    ) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        menuItem.keyEquivalentModifierMask = modifierMask
        menuItem.target = target
        menuItem.identifier = identifier.map { NSUserInterfaceItemIdentifier($0) }
        return menuItem
    }
}
