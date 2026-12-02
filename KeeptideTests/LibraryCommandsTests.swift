import AppKit
import Carbon.HIToolbox
import XCTest
@testable import Keeptide

@MainActor
final class LibraryCommandsTests: XCTestCase {
    /// The library's commands read the key window as they validate: quick access left open by another test would turn
    /// them off in every test here.
    override func setUp() async throws {
        try await super.setUp()
        await MainActor.run {
            XCTAssertNotEqual(NSApp.keyWindow?.isQuickAccess, true, "Quick access is open from another test")
        }
    }

    func testFileMenuExposesNewAndSaveWithoutReplacingNativeEditCommands() throws {
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let file = try XCTUnwrap(menu.items.first { $0.title == "File" }?.submenu)
        let create = try XCTUnwrap(file.items.first { $0.action == #selector(LibraryWindowController.newDocument(_:)) })
        XCTAssertEqual(create.keyEquivalent, "n")
        XCTAssertEqual(create.keyEquivalentModifierMask, .command)
        let save = try XCTUnwrap(file.items.first { $0.action == #selector(LibraryWindowController.saveDocument(_:)) })
        XCTAssertEqual(save.keyEquivalent, "s")
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)
        XCTAssertEqual(edit.items.first { $0.action == #selector(NSText.copy(_:)) }?.keyEquivalent, "c")
        XCTAssertEqual(edit.items.first { $0.action == Selector(("undo:")) }?.keyEquivalent, "z")
    }

    func testDocumentFindAndLibrarySearchHaveDistinctNativeCommands() throws {
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)
        let find = try XCTUnwrap(edit.items.first { $0.action == #selector(NSTextView.performFindPanelAction(_:)) })
        XCTAssertEqual(find.keyEquivalent, "f")
        XCTAssertEqual(find.keyEquivalentModifierMask, .command)
        XCTAssertEqual(find.tag, Int(NSFindPanelAction.showFindPanel.rawValue))
        let search = try XCTUnwrap(edit.items.first { $0.action == #selector(LibraryWindowController.searchLibrary(_:)) })
        XCTAssertEqual(search.keyEquivalent, "f")
        XCTAssertEqual(search.keyEquivalentModifierMask, [.command, .shift])
        let copy = try XCTUnwrap(edit.items.first { $0.action == #selector(LibraryWindowController.copyEntireItem(_:)) })
        XCTAssertEqual(copy.keyEquivalent, "c")
        XCTAssertEqual(copy.keyEquivalentModifierMask, [.command, .shift])
    }

    func testEditMenuUndoesACollectionChangeWithoutTakingCommandZ() throws {
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)
        let undo = try XCTUnwrap(edit.items.first {
            $0.action == #selector(LibraryWindowController.undoCollectionChange(_:))
        })
        XCTAssertEqual(undo.title, "Undo Collection Change")
        XCTAssertEqual(undo.keyEquivalent, "")

        // Nothing to undo yet.
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        XCTAssertFalse(controller.validateMenuItem(undo))
    }

    func testCommandFOutsideTheEditorSearchesTheLibrary() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let find = NSMenuItem(title: "Find in Note…", action: #selector(NSTextView.performFindPanelAction(_:)),
                              keyEquivalent: "f")
        find.tag = Int(NSFindPanelAction.showFindPanel.rawValue)

        // The editor answers ⌘F itself; with the list or the sidebar in front, the window controller does.
        controller.performFindPanelAction(find)

        XCTAssertEqual(controller.commands.searchRequest, 1)
    }

    func testLibrarySearchWaitsWhileAFieldIsComposing() throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        try XCTUnwrap(window.contentView).addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        fieldEditor.setMarkedText(
            "ni", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        // ⇧⌘F would commit the composition and move the keyboard away; it waits instead.
        controller.searchLibrary(nil)
        XCTAssertEqual(controller.commands.searchRequest, 0)
        XCTAssertTrue(fieldEditor.hasMarkedText())

        fieldEditor.unmarkText()
        controller.searchLibrary(nil)
        XCTAssertEqual(controller.commands.searchRequest, 1)
    }

    func testViewMenuShowsTheSidebarAndMovesBetweenLists() throws {
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let view = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        func item(_ action: Selector) throws -> NSMenuItem { try XCTUnwrap(view.items.first { $0.action == action }) }

        let sidebar = try item(#selector(LibraryWindowController.toggleLibrarySidebar(_:)))
        XCTAssertEqual(sidebar.keyEquivalent, "s")
        XCTAssertEqual(sidebar.keyEquivalentModifierMask, [.control, .command])
        let previous = try item(#selector(LibraryWindowController.selectPreviousList(_:)))
        XCTAssertEqual(previous.keyEquivalent, "[")
        XCTAssertEqual(previous.keyEquivalentModifierMask, .command)
        let next = try item(#selector(LibraryWindowController.selectNextList(_:)))
        XCTAssertEqual(next.keyEquivalent, "]")
        XCTAssertEqual(next.keyEquivalentModifierMask, .command)
        let choose = try item(#selector(LibraryWindowController.chooseList(_:)))
        XCTAssertEqual(choose.keyEquivalent, "l")
        XCTAssertEqual(choose.keyEquivalentModifierMask, .command)

        let file = try XCTUnwrap(menu.items.first { $0.title == "File" }?.submenu)
        let newCollection = try XCTUnwrap(file.items.first {
            $0.action == #selector(LibraryWindowController.newCollection(_:))
        })
        XCTAssertEqual(newCollection.title, "New Collection…")
        XCTAssertEqual(newCollection.keyEquivalent, "n")
        XCTAssertEqual(newCollection.keyEquivalentModifierMask, [.shift, .command])
    }

    func testToggleSidebarFlipsTheExplicitPreference() {
        XCTAssertEqual(LibraryLayoutPolicy.preference(toggling: .visible), .hidden)
        XCTAssertEqual(LibraryLayoutPolicy.preference(toggling: .hidden), .shown)

        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        controller.toggleLibrarySidebar(nil)
        controller.toggleLibrarySidebar(nil)

        XCTAssertEqual(controller.commands.sidebarToggleRequest, 2)
    }

    func testListCommandsWaitWhileTheEditorOrACompositionHasTheKeyboard() throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let next = NSMenuItem(
            title: "Next List", action: #selector(LibraryWindowController.selectNextList(_:)), keyEquivalent: "]"
        )
        let previous = NSMenuItem(
            title: "Previous List", action: #selector(LibraryWindowController.selectPreviousList(_:)), keyEquivalent: "["
        )

        // Nothing has the keyboard: the lists move, though not before the first one.
        XCTAssertTrue(controller.validateMenuItem(next))
        XCTAssertFalse(controller.validateMenuItem(previous), "Recent Clips is the first list")

        // The body editor indents with ⌘[ and ⌘], so the lists stay.
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        content.addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertFalse(controller.validateMenuItem(next))

        // A one-line field, like the search field, does not indent: the lists move.
        let field = NSTextField(frame: NSRect(x: 0, y: 50, width: 200, height: 22))
        content.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(fieldEditor.isFieldEditor)
        XCTAssertTrue(controller.validateMenuItem(next))

        // Unless it is composing: the input method keeps the keys.
        fieldEditor.setMarkedText(
            "ni", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(fieldEditor.hasMarkedText())
        XCTAssertFalse(controller.validateMenuItem(next))
    }

    func testItemMenuNamesTheCommandsForTheSelection() throws {
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let item = try XCTUnwrap(menu.items.first { $0.title == "Item" }?.submenu)
        func command(_ action: Selector) throws -> NSMenuItem { try XCTUnwrap(item.items.first { $0.action == action }) }

        let favorite = try command(#selector(LibraryWindowController.toggleFavorite(_:)))
        XCTAssertEqual(favorite.keyEquivalent, "d")
        XCTAssertEqual(favorite.keyEquivalentModifierMask, .command)
        // ⇧⌘M, not ⇧⌘S, which a Mac reserves for Save As or Duplicate.
        let collection = try command(#selector(LibraryWindowController.chooseCollection(_:)))
        XCTAssertEqual(collection.keyEquivalent, "m")
        XCTAssertEqual(collection.keyEquivalentModifierMask, [.shift, .command])
        let removeFromCollection = try command(#selector(LibraryWindowController.removeFromCollection(_:)))
        XCTAssertEqual(removeFromCollection.identifier?.rawValue, "ItemMenu-RemoveFromCollection")
        let types = try XCTUnwrap(item.items.first { $0.title == "Type" }?.submenu)
        XCTAssertEqual(types.items.map(\.title), ["Text", "Prompt", "Code", "Markdown", "Prompt Template"])
        XCTAssertEqual(types.items.map(\.tag), [0, 1, 2, 3, 4])
        XCTAssertEqual(Set(types.items.compactMap(\.identifier)).count, 5)
        XCTAssertEqual(LibraryWindowController.snippetKinds, [.plainText, .prompt, .code, .markdown, .promptTemplate])
        _ = try command(#selector(LibraryWindowController.showLinkedItem(_:)))
        let delete = try command(#selector(LibraryWindowController.moveToRecentlyDeleted(_:)))
        XCTAssertEqual(delete.keyEquivalent, "\u{8}")
        XCTAssertEqual(delete.keyEquivalentModifierMask, .command)
        let recover = try command(#selector(LibraryWindowController.recoverDeletedItem(_:)))
        XCTAssertEqual(recover.title, "Recover")
        let deletePermanently = try command(#selector(LibraryWindowController.deleteDeletedItemPermanently(_:)))
        XCTAssertEqual(deletePermanently.title, "Delete Permanently…")
        // A row's context menu repeats these titles; the Item menu's own identifiers tell them apart.
        XCTAssertEqual([favorite, collection, delete, recover, deletePermanently].compactMap(\.identifier?.rawValue),
                       ["ItemMenu-Favorite", "ItemMenu-Collection", "ItemMenu-MoveToRecentlyDeleted",
                        "ItemMenu-Recover", "ItemMenu-DeletePermanently"])

        let view = try XCTUnwrap(menu.items.first { $0.title == "View" }?.submenu)
        let inspector = try XCTUnwrap(view.items.first {
            $0.action == #selector(LibraryWindowController.toggleLibraryInspector(_:))
        })
        XCTAssertEqual(inspector.keyEquivalent, "i")
        XCTAssertEqual(inspector.keyEquivalentModifierMask, [.control, .command])

        // A new save is undone from the Edit menu, apart from ⌘Z.
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)
        let undoSave = try XCTUnwrap(edit.items.first {
            $0.action == #selector(LibraryWindowController.undoSaveAsSnippet(_:))
        })
        XCTAssertEqual(undoSave.title, "Undo Save as Snippet")
        XCTAssertEqual(undoSave.identifier?.rawValue, "LibraryUndoNewSave")
        XCTAssertEqual(undoSave.keyEquivalent, "")
        XCTAssertFalse(LibraryWindowController(session: CaptureSession(), autosaveName: nil).validateMenuItem(undoSave))
    }

    func testItemCommandsFollowTheSelection() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        func item(_ action: Selector, tag: Int = 0) -> NSMenuItem {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            item.tag = tag
            return item
        }
        let favorite = item(#selector(LibraryWindowController.toggleFavorite(_:)))
        let collection = item(#selector(LibraryWindowController.chooseCollection(_:)))
        let removeFromCollection = item(#selector(LibraryWindowController.removeFromCollection(_:)))
        let markdown = item(#selector(LibraryWindowController.setSnippetKind(_:)), tag: 3)
        let code = item(#selector(LibraryWindowController.setSnippetKind(_:)), tag: 2)
        let linked = item(#selector(LibraryWindowController.showLinkedItem(_:)))
        let inspector = item(#selector(LibraryWindowController.toggleLibraryInspector(_:)))

        // Nothing selected: nothing to act on.
        XCTAssertFalse(controller.validateMenuItem(favorite))
        XCTAssertFalse(controller.validateMenuItem(collection))
        XCTAssertFalse(controller.validateMenuItem(removeFromCollection))
        XCTAssertTrue(removeFromCollection.isHidden)
        XCTAssertFalse(controller.validateMenuItem(markdown))
        XCTAssertFalse(controller.validateMenuItem(linked))
        XCTAssertTrue(controller.validateMenuItem(inspector))
        XCTAssertEqual(inspector.title, "Show Inspector")

        // A favorite Markdown snippet, open, saved from a clip still in Recent Clips.
        let snippet = Self.entry(.memo, isFavorite: true)
        let clip = ContentRef(itemID: snippet.id, facet: .history, version: ContentVersion(),
                              digest: Data(repeating: 2, count: 32))
        var details = LibraryItemDetails(createdAt: Date(), lastCopiedAt: Date(), copyCount: 1)
        details.isFavorite = true
        details.originalClip = .available(clip)
        let open = LibrarySelectionState.OpenItem(ref: snippet.ref, details: details, kind: .markdown, isReadOnly: false)
        controller.commands.updateItemContext(LibraryItemContext(
            selection: .make(entries: [snippet], open: open, hasCollections: true, canDelete: true),
            inspectorIsPresented: true
        ))

        XCTAssertTrue(controller.validateMenuItem(favorite))
        XCTAssertEqual(favorite.title, "Remove from Favorites")
        XCTAssertTrue(controller.validateMenuItem(collection))
        XCTAssertEqual(collection.title, "Add to Collection…")
        // Outside a collection there is no collection to remove it from.
        XCTAssertFalse(controller.validateMenuItem(removeFromCollection))
        XCTAssertTrue(removeFromCollection.isHidden)
        XCTAssertTrue(controller.validateMenuItem(markdown))
        XCTAssertEqual(markdown.state, .on)
        XCTAssertTrue(controller.validateMenuItem(code))
        XCTAssertEqual(code.state, .off)
        XCTAssertTrue(controller.validateMenuItem(linked))
        XCTAssertEqual(linked.title, "Show in Recent Clips")
        XCTAssertTrue(controller.validateMenuItem(inspector))
        XCTAssertEqual(inspector.title, "Hide Inspector")

        // In a collection the snippet is in, the Item menu can take it out.
        let prompts = CollectionValue(name: "Prompts", color: "blue")
        controller.commands.updateItemContext(LibraryItemContext(
            selection: .make(entries: [snippet], open: open, hasCollections: true, canDelete: true),
            removableCollection: prompts
        ))
        XCTAssertTrue(controller.validateMenuItem(removeFromCollection))
        XCTAssertFalse(removeFromCollection.isHidden)
        XCTAssertEqual(removeFromCollection.title, "Remove from “Prompts”")
        controller.removeFromCollection(removeFromCollection)
        XCTAssertEqual(controller.commands.removeFromCollectionRequest, 1)
    }

    func testRecentlyDeletedCommandsActOnTheSelectedFacet() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let recover = NSMenuItem(title: "Recover", action: #selector(LibraryWindowController.recoverDeletedItem(_:)),
                                 keyEquivalent: "")
        let delete = NSMenuItem(title: "Delete Permanently…",
                                action: #selector(LibraryWindowController.deleteDeletedItemPermanently(_:)),
                                keyEquivalent: "")
        XCTAssertFalse(controller.validateMenuItem(recover))
        XCTAssertFalse(controller.validateMenuItem(delete))

        // A snippet past its recovery window can only be deleted for good.
        let expired = TrashFacetSnapshot(identity: .memo(itemID: ItemID(), memoID: UUID()), title: "Synthetic",
                                         deletedAt: Date(), purgeAfter: Date(), canRestore: false)
        controller.commands.updateItemContext(LibraryItemContext(isRecentlyDeleted: true, deleted: expired))
        XCTAssertFalse(controller.validateMenuItem(recover))
        XCTAssertTrue(controller.validateMenuItem(delete))

        controller.recoverDeletedItem(recover)
        controller.deleteDeletedItemPermanently(delete)
        XCTAssertEqual(controller.commands.recoverRequest, 1)
        XCTAssertEqual(controller.commands.permanentDeleteRequest, 1)
    }

    func testCommandDeleteMovesItemsOnlyFromAList() throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let delete = NSMenuItem(title: "Move to Recently Deleted",
                                action: #selector(LibraryWindowController.moveToRecentlyDeleted(_:)),
                                keyEquivalent: "\u{8}")
        // The window's own view reports its selection as it lays out, so the test's goes in just before each check.
        let context = LibraryItemContext(
            selection: .make(entries: [Self.entry(.memo)], open: nil, hasCollections: false, canDelete: true)
        )

        // In the editor ⌘⌫ deletes to the start of the line.
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        content.addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        controller.commands.updateItemContext(context)
        XCTAssertFalse(controller.validateMenuItem(delete))

        // From the list it moves the selection to Recently Deleted.
        let list = KeyboardTable(frame: NSRect(x: 0, y: 50, width: 200, height: 100))
        content.addSubview(list)
        XCTAssertTrue(window.makeFirstResponder(list))
        XCTAssertTrue(window.firstResponder === list)
        controller.commands.updateItemContext(context)
        XCTAssertTrue(controller.validateMenuItem(delete))
        controller.moveToRecentlyDeleted(delete)
        XCTAssertEqual(controller.commands.deleteRequest, 1)
    }

    func testTheLibrarysCommandsStayOffWhileQuickAccessHasTheKeys() async throws {
        // A library over a session of its own, so that it can save and export too. The menu bar's library commands go
        // to its window controller while the window is open, and to the app, which opens it, while it is closed.
        let session = try await makeSession()
        let library = LibraryWindowController(session: session, autosaveName: nil, setActivationPolicy: { _ in })
        let window = try XCTUnwrap(library.window)
        addTeardownBlock { @MainActor in window.close() }
        let list = KeyboardTable(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        try XCTUnwrap(window.contentView).addSubview(list)
        let app = AppDelegate()
        app.environment = AppEnvironment(captureSession: session)
        let items = menuItems(in: ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide"))
        // A favorite snippet saved from a clip is selected and open, in the collection the library shows, and a list
        // has the keys.
        let snippet = Self.entry(.memo, isFavorite: true)
        var details = LibraryItemDetails(createdAt: Date(), lastCopiedAt: Date(), copyCount: 1)
        details.isFavorite = true
        details.originalClip = .available(Self.ref(.history, of: snippet.id))
        let open = LibrarySelectionState.OpenItem(ref: snippet.ref, details: details, kind: .markdown,
                                                  isReadOnly: false)
        let context = LibraryItemContext(
            selection: .make(entries: [snippet], open: open, hasCollections: true, canDelete: true),
            removableCollection: CollectionValue(name: "Prompts", color: "blue")
        )
        // The window's own view reports the library's state as it lays out, so the test's goes in before each check.
        func enabled() -> [String] {
            XCTAssertTrue(window.makeFirstResponder(list))
            library.commands.updateItemContext(context)
            library.commands.updateExportContext(refs: [snippet.ref], isRecentlyDeleted: false)
            return enabledCommands(in: items, library: library, app: app)
        }

        // Nothing in quick access has the keys: the commands follow the library.
        let on = enabled()
        XCTAssertTrue(Set(on).isSuperset(of: [
            "newDocument:", "newCollection:", "saveDocument:", "exportLibrary:", "exportSelected:", "searchLibrary:",
            "copyEntireItem:", "toggleLibrarySidebar:", "chooseList:", "toggleFavorite:", "moveToRecentlyDeleted:",
            "App showSettings:", "App newDocument:", "App exportLibrary:", "App searchLibrary:",
        ]), "\(on)")

        // Quick access has the keys: none of them is on, wherever it would go. Settings… is the app's, which the
        // panel's own menu opens too. The items' titles still follow the library.
        let panel = PanelController()
        panel.show()
        addTeardownBlock { @MainActor in panel.close() }
        try await SearchTestSupport.waitUntil { NSApp.keyWindow?.isQuickAccess == true }
        let favorite = try XCTUnwrap(items.first { $0.action == #selector(LibraryWindowController.toggleFavorite(_:)) })
        favorite.title = "Add to Favorites"
        XCTAssertEqual(enabled(), ["App showSettings:"])
        XCTAssertEqual(favorite.title, "Remove from Favorites")

        // Closed, it leaves them as they were.
        panel.close()
        try await SearchTestSupport.waitUntil { NSApp.keyWindow?.isQuickAccess != true }
        XCTAssertEqual(enabled(), on)
    }

    func testTheLibrarysCommandsStayOffWhileASheetOverQuickAccessHasTheKeys() async throws {
        let library = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let libraryWindow = try XCTUnwrap(library.window)
        addTeardownBlock { @MainActor in libraryWindow.close() }
        let app = AppDelegate()
        let items = menuItems(in: ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide"))
        let on = enabledCommands(in: items, library: library, app: app)
        XCTAssertTrue(Set(on).isSuperset(of: [
            "newDocument:", "searchLibrary:", "toggleLibrarySidebar:", "App newDocument:", "App searchLibrary:",
        ]), "\(on)")

        // A sheet over the panel takes the keys from it, as the file-access sheet does: the commands stay off.
        let panel = PanelController()
        let window = try XCTUnwrap(panel.window)
        panel.show()
        addTeardownBlock { @MainActor in panel.close() }
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 120), styleMask: [.titled],
                            backing: .buffered, defer: false)
        window.beginSheet(sheet, completionHandler: { _ in })
        addTeardownBlock { @MainActor in
            if window.attachedSheet === sheet { window.endSheet(sheet) }
            sheet.orderOut(nil)
        }
        try await SearchTestSupport.waitUntil { NSApp.keyWindow === sheet }
        XCTAssertTrue(sheet.isQuickAccess)
        XCTAssertEqual(enabledCommands(in: items, library: library, app: app), ["App showSettings:"])

        // Gone, the sheet is no part of quick access, and the library's window never is. Closed, quick access leaves
        // the commands as they were.
        window.endSheet(sheet)
        try await SearchTestSupport.waitUntil { window.attachedSheet == nil }
        XCTAssertFalse(sheet.isQuickAccess)
        XCTAssertFalse(libraryWindow.isQuickAccess)
        panel.close()
        try await SearchTestSupport.waitUntil { NSApp.keyWindow?.isQuickAccess != true }
        XCTAssertEqual(enabledCommands(in: items, library: library, app: app), on)
    }

    func testNoMenuCommandActsOnTheLibraryBehindQuickAccess() async throws {
        // A snippet is open in the library, its text has the window's keys, and the window shows. Once quick access has
        // the keys, the library window is the main one behind it.
        let session = try await makeSession()
        let service = try XCTUnwrap(session.libraryService)
        let workspace = try XCTUnwrap(session.libraryWorkspace)
        await workspace.open(try await service.create(MemoDraft(title: "Synthetic", body: "Synthetic body")))
        let library = LibraryWindowController(session: session, autosaveName: nil, setActivationPolicy: { _ in })
        let libraryWindow = try XCTUnwrap(library.window)
        addTeardownBlock { @MainActor in libraryWindow.close() }
        libraryWindow.makeKeyAndOrderFront(nil)
        try await SearchTestSupport.waitUntil(timeout: .seconds(10)) {
            libraryWindow.contentView?.layoutSubtreeIfNeeded()
            return Self.snippetText(in: libraryWindow) != nil
        }
        let text = try XCTUnwrap(Self.snippetText(in: libraryWindow))
        XCTAssertTrue(libraryWindow.makeFirstResponder(text))
        let panel = PanelController()
        panel.show()
        addTeardownBlock { @MainActor in panel.close() }
        try await SearchTestSupport.waitUntil {
            NSApp.keyWindow?.isQuickAccess == true && NSApp.mainWindow === libraryWindow
        }

        // The lists have the panel's keys, and nothing in the panel takes text commands. Each item in the menu bar with
        // no target of its own goes where AppKit sends it; none that is on is the library's, Paste and Find in Note…
        // into the snippet's text and Show Inspector among them.
        panel.perform(.cycleFocus(forward: true))
        XCTAssertFalse(panel.window?.firstResponder is NSTextView)
        XCTAssertTrue(libraryWindow.firstResponder === text)
        let on = try menuItems(in: XCTUnwrap(NSApp.mainMenu)).filter { item in
            guard item.target == nil, let action = item.action else { return false }
            let target = NSApp.target(forAction: action, to: nil, from: item)
            guard Self.validates(item, at: target) else { return false }
            XCTAssertFalse(Self.belongs(target, to: libraryWindow), "\(item.title) acts on the library")
            return true
        }.compactMap(\.action)
        for action in [#selector(NSText.paste(_:)), #selector(NSText.selectAll(_:)),
                       #selector(NSTextView.performFindPanelAction(_:)),
                       #selector(LibraryWindowController.toggleLibraryInspector(_:))] {
            XCTAssertFalse(on.contains(action), NSStringFromSelector(action))
        }
        XCTAssertTrue(on.contains(#selector(AppDelegate.showSettings(_:))))
        // Close All, which AppKit adds to the Window menu, is the app's, and would close the library window too: the
        // panel takes it, and closes only itself.
        let closeAll = NSMenuItem(title: "Close All", action: NSSelectorFromString("closeAll:"), keyEquivalent: "w")
        let closing = NSApp.target(forAction: try XCTUnwrap(closeAll.action), to: nil, from: closeAll)
        XCTAssertTrue(closing as AnyObject? === panel.window)
        XCTAssertTrue(Self.validates(closeAll, at: closing))
        NSApp.sendAction(try XCTUnwrap(closeAll.action), to: nil, from: closeAll)
        XCTAssertFalse(panel.isSessionOpen)
        XCTAssertTrue(libraryWindow.isVisible)
    }

    func testTheItemMenuExtractsTheTextInAnImageInAGroupOfItsOwn() throws {
        let menu = ApplicationMenuBuilder.makeMainMenu(applicationName: "Keeptide")
        let item = try XCTUnwrap(menu.items.first { $0.title == "Item" }?.submenu)
        let index = try XCTUnwrap(item.items.firstIndex {
            $0.action == #selector(LibraryWindowController.extractText(_:))
        })
        let extract = item.items[index]

        XCTAssertEqual(extract.title, "Extract Text")
        XCTAssertEqual(extract.keyEquivalent, "t")
        XCTAssertEqual(extract.keyEquivalentModifierMask, [.shift, .command])
        // Then what the column's buttons do, for the keyboard too.
        let group = Array(item.items[index...index + 4])
        XCTAssertEqual(group.map(\.title),
                       ["Extract Text", "Translate", "Translate To", "Copy Text", "Save Text as Snippet"])
        XCTAssertEqual(group[1].keyEquivalent, "t")
        XCTAssertEqual(group[1].keyEquivalentModifierMask, .command)
        // Translate To is a submenu, AppKit's to open.
        XCTAssertEqual([group[0], group[1], group[3], group[4]].map(\.action),
                       [#selector(LibraryWindowController.extractText(_:)),
                        #selector(LibraryWindowController.translateItem(_:)),
                        #selector(LibraryWindowController.copyResultText(_:)),
                        #selector(LibraryWindowController.saveResultTextAsSnippet(_:))])
        XCTAssertNotNil(group[2].submenu?.delegate, "Translate To lists its languages as it opens")
        XCTAssertEqual(group.compactMap(\.identifier?.rawValue),
                       ["ItemMenu-ExtractText", "ItemMenu-Translate", "ItemMenu-TranslateTo",
                        "ItemMenu-CopyResultText", "ItemMenu-SaveResultText"])
        // After the item's favorite, collections and type, and before Show Snippet.
        XCTAssertTrue(item.items[index - 1].isSeparatorItem)
        XCTAssertEqual(item.items[index - 2].title, "Type")
        XCTAssertTrue(item.items[index + 5].isSeparatorItem)
    }

    func testTranslateIsForOneTextOrImageWhoseContentCanBeRead() {
        func state(_ entries: [LibraryEntry]) -> LibrarySelectionState {
            .make(entries: entries, open: nil, hasCollections: false, canDelete: true)
        }
        XCTAssertTrue(state([Self.entry(.history)]).canTranslate)
        XCTAssertTrue(state([Self.entry(.memo, kind: .image)]).canTranslate)
        XCTAssertFalse(state([Self.entry(.history, kind: .url)]).canTranslate)
        XCTAssertFalse(state([Self.entry(.history, kind: .file)]).canTranslate)
        XCTAssertFalse(state([Self.entry(.history), Self.entry(.history)]).canTranslate)
        var details = LibraryItemDetails(createdAt: Date(), lastCopiedAt: Date(), copyCount: 1)
        details.integrity = .requiresRelocation
        let text = Self.entry(.history)
        let open = LibrarySelectionState.OpenItem(ref: text.ref, details: details, kind: .plainText, isReadOnly: true)
        XCTAssertFalse(LibrarySelectionState.make(entries: [text], open: open, hasCollections: false,
                                                  canDelete: true).canTranslate)
    }

    func testTranslateIsForwardedAsARequestAndTranslateToListsTheLanguagesAsItOpens() throws {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let translate = NSMenuItem(title: "Translate", action: #selector(LibraryWindowController.translateItem(_:)),
                                   keyEquivalent: "t")
        XCTAssertFalse(controller.validateMenuItem(translate))
        controller.commands.updateItemContext(LibraryItemContext(canTranslate: true))
        XCTAssertTrue(controller.validateMenuItem(translate))

        controller.translateItem(translate)
        XCTAssertEqual(controller.commands.translationRequest?.code, nil)
        XCTAssertEqual(controller.commands.translationRequest?.generation, 1)

        // Translate To: the languages for the selected item, as the language menu lists them, the chosen one checked.
        controller.commands.languageMenuForSelection = {
            TranslationLanguageMenu(
                preferred: [.init(code: "en", name: "English", note: nil, isChosen: false)],
                others: [.init(code: "ja", name: "Japanese", note: .notDownloaded, isChosen: true)]
            )
        }
        let menu = NSMenu(title: "Translate To")
        // Only while the library is in front: behind Settings, or closed, it has nothing to translate.
        LibraryTranslateToMenu.shared.isLibraryInFront = { false }
        LibraryTranslateToMenu.shared.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map(\.title), ["No Item to Translate"])
        var target: AnyObject?
        var action: Selector?
        XCTAssertFalse(LibraryTranslateToMenu.shared.menuHasKeyEquivalent(
            menu, for: try key("a", code: kVK_ANSI_A, modifiers: .command), target: &target, action: &action))
        LibraryTranslateToMenu.shared.isLibraryInFront = { true }
        LibraryTranslateToMenu.shared.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map(\.title), ["English", "", "Japanese"])
        XCTAssertEqual(menu.items.last?.state, .on)
        XCTAssertEqual(menu.items.last?.badge?.stringValue, TranslationLanguageMenu.Note.notDownloaded.title)
        menu.performActionForItem(at: 2)
        XCTAssertEqual(controller.commands.translationRequest?.code, "ja")
        XCTAssertEqual(controller.commands.translationRequest?.generation, 2)
        // Nothing to translate: it says so.
        controller.commands.updateItemContext(LibraryItemContext(canTranslate: false))
        LibraryTranslateToMenu.shared.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map(\.title), ["No Item to Translate"])
        XCTAssertFalse(menu.items[0].isEnabled)
    }

    func testTheLanguagesAreReadAgainEachTimeTheWindowShows() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil,
                                                 setActivationPolicy: { _ in })
        addTeardownBlock { controller.window?.close() }
        XCTAssertEqual(controller.commands.shownGeneration, 0)

        controller.show()
        controller.show()

        XCTAssertEqual(controller.commands.shownGeneration, 2)
    }

    func testCopyAndSaveAreNamedForTheResultTheColumnShows() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let copy = NSMenuItem(title: "Copy Text", action: #selector(LibraryWindowController.copyResultText(_:)),
                              keyEquivalent: "")
        let save = NSMenuItem(title: "Save Text as Snippet",
                              action: #selector(LibraryWindowController.saveResultTextAsSnippet(_:)), keyEquivalent: "")
        controller.commands.updateItemContext(LibraryItemContext(resultColumnIsOpen: true))
        controller.commands.resultColumnHasText = { true }
        controller.commands.resultColumnName = { "Translation" }

        _ = controller.validateMenuItem(copy)
        _ = controller.validateMenuItem(save)

        XCTAssertEqual(copy.title, "Copy Translation")
        XCTAssertEqual(save.title, "Save Translation as Snippet")
    }

    func testTheTextBesideAnImageIsCopiedAndSavedFromTheItemMenuOnceItIsWhole() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let copy = NSMenuItem(title: "Copy Text", action: #selector(LibraryWindowController.copyResultText(_:)),
                              keyEquivalent: "")
        let save = NSMenuItem(title: "Save Text as Snippet",
                              action: #selector(LibraryWindowController.saveResultTextAsSnippet(_:)), keyEquivalent: "")
        XCTAssertFalse(controller.validateMenuItem(copy))
        XCTAssertFalse(controller.validateMenuItem(save))
        // Open, but its text isn't whole yet.
        controller.commands.updateItemContext(LibraryItemContext(resultColumnIsOpen: true))
        controller.commands.resultColumnHasText = { false }
        XCTAssertFalse(controller.validateMenuItem(copy))

        controller.commands.resultColumnHasText = { true }
        XCTAssertTrue(controller.validateMenuItem(copy))
        XCTAssertTrue(controller.validateMenuItem(save))
        controller.copyResultText(copy)
        controller.saveResultTextAsSnippet(save)

        XCTAssertEqual(controller.commands.copyResultTextRequest, 1)
        XCTAssertEqual(controller.commands.saveResultTextRequest, 1)
    }

    func testExtractTextWaitsWhileACompositionHasTheKeyboard() throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let extract = NSMenuItem(title: "Extract Text", action: #selector(LibraryWindowController.extractText(_:)),
                                 keyEquivalent: "t")
        controller.commands.updateItemContext(LibraryItemContext(canExtractText: true))
        let field = NSTextField(frame: NSRect(x: 0, y: 50, width: 200, height: 22))
        content.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(controller.validateMenuItem(extract))

        fieldEditor.setMarkedText(
            "ni", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        XCTAssertFalse(controller.validateMenuItem(extract), "The input method keeps ⇧⌘T while it composes")
    }

    func testExtractTextIsForOneImageWhoseContentCanBeRead() {
        let image = Self.entry(.history, kind: .image)
        var details = LibraryItemDetails(createdAt: Date(), lastCopiedAt: Date(), copyCount: 1)
        func state(_ entries: [LibraryEntry], details: LibraryItemDetails? = nil) -> LibrarySelectionState {
            let open = details.map {
                LibrarySelectionState.OpenItem(ref: entries[0].ref, details: $0, kind: .plainText, isReadOnly: true)
            }
            return .make(entries: entries, open: open, hasCollections: false, canDelete: true)
        }

        XCTAssertTrue(state([image], details: details).canExtractText)
        // A snippet saved from an image is one too.
        XCTAssertTrue(state([Self.entry(.memo, kind: .image)]).canExtractText)
        // Not a text, a link or a file, nor two images at once.
        XCTAssertFalse(state([Self.entry(.history)]).canExtractText)
        XCTAssertFalse(state([Self.entry(.history, kind: .url)]).canExtractText)
        XCTAssertFalse(state([Self.entry(.history, kind: .file)]).canExtractText)
        XCTAssertFalse(state([image, Self.entry(.history, kind: .image)]).canExtractText)
        XCTAssertFalse(state([]).canExtractText)
        // Not an image whose content can't be read.
        details.integrity = .requiresRelocation
        XCTAssertFalse(state([image], details: details).canExtractText)
    }

    func testExtractTextIsForwardedAsARequestWhereTheLibraryCanRecognizeText() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let extract = NSMenuItem(title: "Extract Text", action: #selector(LibraryWindowController.extractText(_:)),
                                 keyEquivalent: "t")
        XCTAssertFalse(controller.validateMenuItem(extract))

        controller.commands.updateItemContext(LibraryItemContext(canExtractText: true))
        XCTAssertTrue(controller.validateMenuItem(extract))
        controller.extractText(extract)

        XCTAssertEqual(controller.commands.extractTextRequest, 1)
    }

    func testEscapeClosesTheResultColumnAndCommandPeriodStopsItsRecognitionWithoutClosingIt() throws {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let window = try XCTUnwrap(controller.window)

        window.cancelOperation(nil)
        XCTAssertEqual(controller.commands.closeResultColumnRequest, 0)
        XCTAssertFalse(controller.commands.cancelResultColumn(isCommandPeriod: true))
        controller.commands.updateItemContext(LibraryItemContext(resultColumnIsOpen: true))
        window.cancelOperation(nil)
        XCTAssertEqual(controller.commands.closeResultColumnRequest, 1)
        // ⌘. stops, so that one pressed just as the recognition ends isn't taken as Escape.
        XCTAssertTrue(controller.commands.cancelResultColumn(isCommandPeriod: true))

        XCTAssertEqual(controller.commands.stopResultColumnRequest, 1)
        XCTAssertEqual(controller.commands.closeResultColumnRequest, 1)
        // Which key asked: ⌘., or ⇧⌘. where the keyboard needs Shift for it, else Escape; held down, it has acted.
        XCTAssertTrue(LibraryWindow.cancelKey(try key(".", code: kVK_ANSI_Period, modifiers: .command)).isCommandPeriod)
        XCTAssertTrue(LibraryWindow.cancelKey(try key(".", code: kVK_ANSI_Period, modifiers: [.command, .shift]))
            .isCommandPeriod)
        XCTAssertFalse(LibraryWindow.cancelKey(try key("\u{1b}", code: kVK_Escape)).isCommandPeriod)
        XCTAssertTrue(LibraryWindow.cancelKey(try key("\u{1b}", code: kVK_Escape, isARepeat: true)).isRepeat)
        XCTAssertFalse(LibraryWindow.cancelKey(nil).isRepeat)
    }

    func testClosingTheWindowClosesTheResultColumn() throws {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil,
                                                 setActivationPolicy: { _ in })
        let window = try XCTUnwrap(controller.window)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))

        XCTAssertEqual(controller.commands.closeResultColumnRequest, 1)
    }

    func testItemCommandsAreForwardedAsRequests() throws {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let prompts = CollectionID()
        let shell = CollectionID()
        controller.commands.updateItemContext(LibraryItemContext(collectionEntries: [
            CollectionMenuEntry(id: "s", role: .collection(shell), title: "Shell", color: "green", isChecked: false),
            CollectionMenuEntry(id: "p", role: .collection(prompts), title: "Prompts", color: "blue", isChecked: true),
            CollectionMenuEntry(id: "new", role: .newCollection, title: "New Collection…", color: nil, isChecked: false),
        ]))

        controller.toggleFavorite(nil)
        controller.toggleLibraryInspector(nil)
        controller.showLinkedItem(nil)
        let code = NSMenuItem(title: "Code", action: #selector(LibraryWindowController.setSnippetKind(_:)),
                              keyEquivalent: "")
        code.tag = 2
        controller.setSnippetKind(code)
        XCTAssertEqual(controller.commands.favoriteRequest, 1)
        XCTAssertEqual(controller.commands.inspectorToggleRequest, 1)
        XCTAssertEqual(controller.commands.showLinkedRequest, 1)
        XCTAssertEqual(controller.commands.kindRequest?.kind, .code)

        // ⇧⌘M's menu lists the same collections as the toolbar's, those the selection is in checked; choosing one
        // adds the selection to it, or takes it out of a checked one.
        let menu = controller.makeCollectionMenu()
        XCTAssertEqual(menu.items.map(\.title), ["Shell", "Prompts", "New Collection…"])
        XCTAssertEqual(menu.items.map(\.state), [.off, .on, .off])
        XCTAssertEqual(Set(menu.items.compactMap(\.identifier)).count, 3)
        menu.performActionForItem(at: 1)
        XCTAssertEqual(controller.commands.collectionRequest?.collectionID, prompts)
        XCTAssertEqual(controller.commands.collectionRequest?.createsCollection, false)
        menu.performActionForItem(at: 2)
        XCTAssertEqual(controller.commands.collectionRequest?.createsCollection, true)
        XCTAssertEqual(controller.commands.collectionRequest?.generation, 2)
    }

    func testTheSelectionDecidesWhatItsActionsDo() {
        let clip = Self.entry(.history)
        var details = LibraryItemDetails(createdAt: Date(), lastCopiedAt: Date(), copyCount: 1)
        details.formatCount = 2
        func open(_ details: LibraryItemDetails) -> LibrarySelectionState.OpenItem {
            .init(ref: clip.ref, details: details, kind: .plainText, isReadOnly: true)
        }

        // A clip not saved yet: copied, saved, starred or filed, each saving it first.
        var state = LibrarySelectionState.make(entries: [clip], open: open(details), hasCollections: true,
                                               canDelete: true)
        XCTAssertTrue(state.canCopy)
        XCTAssertTrue(state.canSave)
        XCTAssertEqual(state.favoriteTitle, "Add to Favorites")
        XCTAssertEqual(state.collectionTitle, "Save to Collection")
        XCTAssertEqual(state.memberships, [[]])
        XCTAssertTrue(state.canFile)
        XCTAssertNil(state.linked)
        XCTAssertNil(state.kind)

        // Saved already: its snippet's star and collection, and the way to it.
        let prompts = CollectionID()
        let snippet = Self.ref(.memo)
        details.savedSnippet = .init(ref: snippet, collectionIDs: [prompts], isFavorite: true)
        state = .make(entries: [clip], open: open(details), hasCollections: true, canDelete: true)
        XCTAssertFalse(state.canSave)
        XCTAssertEqual(state.saveHelp, "Already in Snippets")
        XCTAssertEqual(state.favoriteTitle, "Remove from Favorites")
        XCTAssertEqual(state.collectionTitle, "Add to Collection")
        XCTAssertEqual(state.memberships, [[prompts]])
        XCTAssertEqual(state.linked, snippet)
        XCTAssertEqual(state.linkedTitle, "Show Snippet")

        // Its formats cannot all be read: nothing that would use them.
        details = LibraryItemDetails(createdAt: Date(), lastCopiedAt: Date(), copyCount: 1)
        details.integrity = .requiresRelocation
        state = .make(entries: [clip], open: open(details), hasCollections: true, canDelete: true)
        XCTAssertFalse(state.canCopy)
        XCTAssertEqual(state.copyHelp, "This clip can't be copied until its content is available.")
        XCTAssertFalse(state.canSave)
        XCTAssertFalse(state.canFavorite)
        XCTAssertFalse(state.canFile)
        XCTAssertTrue(state.canDelete)

        // Several clips: one copy at a time, but saved together.
        let other = Self.entry(.history, isMemo: true)
        state = .make(entries: [clip, other], open: open(details), hasCollections: false, canDelete: true)
        XCTAssertFalse(state.canCopy)
        XCTAssertEqual(state.copyHelp, "Select one item to copy.")
        XCTAssertTrue(state.canSave)
        XCTAssertTrue(state.savesIntoCollection)
        // Without a collection the toolbar has none to offer.
        XCTAssertFalse(state.canFile)

        // Nothing selected: nothing to act on.
        state = .make(entries: [], open: open(details), hasCollections: true, canDelete: true)
        XCTAssertFalse(state.canCopy || state.canSave || state.canFavorite || state.canFile || state.canDelete)
    }

    /// A capture session over a temporary library of its own, shut down and removed as the test ends.
    private func makeSession() async throws -> CaptureSession {
        let configuration = CaptureTestConfiguration(id: UUID())
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)
        addTeardownBlock { @MainActor in
            await session.shutdown()
            try? FileManager.default.removeItem(at: configuration.directory)
            UserDefaults(suiteName: configuration.preferencesSuite)?
                .removePersistentDomain(forName: configuration.preferencesSuite)
            NSPasteboard(name: .init(configuration.pasteboardName)).releaseGlobally()
        }
        XCTAssertTrue(session.isReady)
        return session
    }

    /// The items in `menu` and its submenus that have an action, in the menu's order.
    private func menuItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in
            (item.action == nil ? [] : [item]) + (item.submenu.map { menuItems(in: $0) } ?? [])
        }
    }

    /// The actions of `items` that `library` and `app` each turn on now, in the menu's order, the app's marked "App".
    /// Items with no target of their own go to the library window's controller while the window is open, and to the
    /// app while it is closed.
    private func enabledCommands(in items: [NSMenuItem], library: LibraryWindowController,
                                 app: AppDelegate) -> [String] {
        let commands = items.filter { $0.target == nil }
        let libraryOn = commands.filter { $0.action.map(library.responds(to:)) == true && library.validateMenuItem($0) }
        let appOn = commands.filter { $0.action.map(app.responds(to:)) == true && app.validateMenuItem($0) }
        return libraryOn.compactMap(\.action).map(NSStringFromSelector)
            + appOn.compactMap(\.action).map { "App " + NSStringFromSelector($0) }
    }

    /// Whether the menu bar would show `item` on, with `target` the object AppKit sends its action to.
    private static func validates(_ item: NSMenuItem, at target: Any?) -> Bool {
        guard let target else { return false }
        if let validating = target as? NSMenuItemValidation { return validating.validateMenuItem(item) }
        if let validating = target as? NSUserInterfaceValidations { return validating.validateUserInterfaceItem(item) }
        return true
    }

    /// Whether `target` is `window`'s: a view in it, the window itself, or a controller of either.
    private static func belongs(_ target: Any?, to window: NSWindow) -> Bool {
        switch target {
        case let view as NSView: view.window === window
        case let other as NSWindow: other === window
        case let controller as NSWindowController: controller.window === window
        case let controller as NSViewController: controller.viewIfLoaded?.window === window
        default: false
        }
    }

    /// The open snippet's text in the library window.
    private static func snippetText(in window: NSWindow) -> NSTextView? {
        views(NSTextView.self, in: window.contentView).first { $0.accessibilityIdentifier() == "SnippetBodyTextView" }
    }

    private static func views<View: NSView>(_ type: View.Type, in root: NSView?) -> [View] {
        guard let root else { return [] }
        return ((root as? View).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    private func key(_ characters: String, code: Int, modifiers: NSEvent.ModifierFlags = [],
                     isARepeat: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: isARepeat,
                                       keyCode: UInt16(code)))
    }

    private static func ref(_ facet: ContentFacet, of itemID: ItemID = ItemID()) -> ContentRef {
        ContentRef(itemID: itemID, facet: facet, version: ContentVersion(), digest: Data(repeating: 1, count: 32))
    }

    /// A row as the library lists it: a clip, or a snippet, of its own item.
    private static func entry(_ facet: ContentFacet, isMemo: Bool? = nil, isFavorite: Bool = false,
                              kind: ContentKind = .text) -> LibraryEntry {
        let itemID = ItemID()
        return LibraryEntry(id: itemID, ref: ref(facet, of: itemID), title: "Synthetic", snippet: nil,
                            lastCopiedAt: Date(), kind: kind, isMemo: isMemo ?? (facet == .memo),
                            isFavorite: isFavorite)
    }
}

/// A list that takes the keyboard while empty, as the library's lists take it once they have rows.
private final class KeyboardTable: NSTableView {
    override var acceptsFirstResponder: Bool { true }
}
