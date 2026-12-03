import AppKit
import SwiftUI
import XCTest
@testable import Keeptide

@MainActor
final class LibraryLayoutTests: XCTestCase {
    func testLongEditableTitleAndNoteStayInsideAResizedLibraryWindow() async throws {
        try await assertEditorFitsResizedLibrary(readOnly: false)
    }

    func testLongReadOnlyCaptureTitleStaysInsideAResizedLibraryWindow() async throws {
        try await assertEditorFitsResizedLibrary(readOnly: true)
    }

    private func assertEditorFitsResizedLibrary(readOnly: Bool) async throws {
        let configuration = CaptureTestConfiguration(id: UUID())
        let title = "处理 Linear ticket " + String(repeating: "A long synthetic title should stay inside its column. ", count: 12)
        let note = readOnly ? "" : String(repeating: "Synthetic note with a long unbroken-token-", count: 14)
        let body = String(repeating: "Readable body text wraps inside the window. 中文内容也应换行。 ", count: 40)
        var historyRef: ContentRef?
        if readOnly {
            let store = try PersistenceController(directory: configuration.directory)
            let capture = try ContentStoreFixtures.capture([[("public.utf8-plain-text", Data(body.utf8))]])
            var item = ContentStoreFixtures.item(capture)
            item.title = title
            try await ContentStoreFixtures.insert(item, capture, into: store)
            historyRef = ContentStoreFixtures.ref(item, capture)
            try await store.close()
        }
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)
        addTeardownBlock { @MainActor in
            await session.shutdown()
            try? FileManager.default.removeItem(at: configuration.directory)
            UserDefaults(suiteName: configuration.preferencesSuite)?
                .removePersistentDomain(forName: configuration.preferencesSuite)
            NSPasteboard(name: .init(configuration.pasteboardName)).releaseGlobally()
        }
        let ref: ContentRef
        if let historyRef {
            ref = historyRef
        } else {
            let service = try XCTUnwrap(session.libraryService)
            ref = try await service.create(MemoDraft(title: title, body: body, note: note))
        }
        let workspace = try XCTUnwrap(session.libraryWorkspace)
        await workspace.open(ref)
        let controller = LibraryWindowController(
            session: session, autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.makeKeyAndOrderFront(nil)

        try await SearchTestSupport.waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return self.views(NSTextView.self, in: window.contentView).contains {
                $0.accessibilityIdentifier() == "SnippetBodyTextView" && $0.string == body
            }
        }
        func bodyEditor() -> NSTextView? {
            views(NSTextView.self, in: window.contentView).first {
                $0.accessibilityIdentifier() == "SnippetBodyTextView"
            }
        }
        func titleField() -> NSTextField? {
            views(NSTextField.self, in: window.contentView).first {
                $0.accessibilityIdentifier() == "SnippetTitleEditor"
            }
        }
        // The note is in the inspector, closed until it is asked for; a clip has none.
        func noteFields() -> [NSTextField] {
            views(NSTextField.self, in: window.contentView).filter {
                $0.accessibilityIdentifier() == "SnippetNoteEditor"
            }
        }
        XCTAssertTrue(noteFields().isEmpty)
        if !readOnly {
            let field = try XCTUnwrap(titleField())
            let restingFrame = field.convert(field.bounds, to: nil)
            XCTAssertTrue(window.makeFirstResponder(field))
            let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
            input.setSelectedRange(NSRange(location: 2, length: 0))
            let insertion = window.convertFromScreen(input.firstRect(forCharacterRange: input.selectedRange(), actualRange: nil))
            XCTAssertGreaterThan(insertion.height, 0)
            // Allow for the ascender and descender of the CJK fallback font.
            XCTAssertEqual(insertion.midY, restingFrame.midY, accuracy: 3,
                           "The insertion point must be centered on the resting mixed-language title.")
            XCTAssertLessThanOrEqual(field.bounds.height, ceil(field.intrinsicContentSize.height) + 1)
            XCTAssertEqual(field.stringValue, title)
            window.makeFirstResponder(nil)
            // The inspector slides in from the trailing edge.
            controller.toggleLibraryInspector(nil)
            try await SearchTestSupport.waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                guard let field = noteFields().first, let content = window.contentView else { return false }
                return field.convert(field.bounds, to: content).maxX <= content.bounds.width
            }
        }

        for width: CGFloat in [1_120, 840, 1_400, 1_120] {
            window.appearance = NSAppearance(named: width == 840 ? .darkAqua : .aqua)
            window.setContentSize(NSSize(width: width, height: 740))
            // Wait for SwiftUI's resize proposal and automatic sidebar transition.
            try await SearchTestSupport.waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                guard let content = window.contentView,
                      content.bounds.width == width,
                      let bodyScrollView = bodyEditor()?.enclosingScrollView,
                      bodyScrollView.bounds.width > 0,
                      let currentTitleField = titleField()
                else { return false }
                let stableViews = [currentTitleField, noteFields().first, bodyScrollView].compactMap { $0 }
                return stableViews.allSatisfy {
                    let rect = $0.convert($0.bounds, to: content)
                    return rect.minX >= 0 && rect.maxX <= width
                }
            }
            let editor = try XCTUnwrap(bodyEditor())
            let currentTitleField = try XCTUnwrap(titleField())
            let noteField = noteFields().first
            for view in [currentTitleField, noteField, try XCTUnwrap(editor.enclosingScrollView)].compactMap({ $0 }) {
                let rect = view.convert(view.bounds, to: window.contentView)
                XCTAssertGreaterThanOrEqual(rect.minX, 0, "\(width): \(rect)")
                XCTAssertLessThanOrEqual(rect.maxX, width, "\(width): \(rect)")
                XCTAssertGreaterThan(rect.width, 0)
            }
            XCTAssertGreaterThanOrEqual(editor.visibleRect.width, editor.bounds.width - 1)
            XCTAssertEqual(editor.string, body)
            XCTAssertEqual(currentTitleField.stringValue, title)
            if let noteField { XCTAssertEqual(noteField.stringValue, note) }
            if readOnly, width == 840 || width == 1_400 {
                let content = try XCTUnwrap(window.contentView)
                let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let image = NSImage(size: content.bounds.size)
                image.addRepresentation(bitmap)
                let attachment = XCTAttachment(image: image)
                attachment.name = "History detail at \(Int(width)) points"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    func testAutomaticSidebarUsesHysteresisNearTheCollapseThreshold() {
        XCTAssertEqual(
            LibraryLayoutPolicy.sidebarVisibility(
                width: 959, preference: .automatic, current: .visible
            ),
            .hidden
        )
        XCTAssertEqual(
            LibraryLayoutPolicy.sidebarVisibility(
                width: 1_001, preference: .automatic, current: .hidden
            ),
            .hidden
        )
        XCTAssertEqual(
            LibraryLayoutPolicy.sidebarVisibility(
                width: 1_041, preference: .automatic, current: .hidden
            ),
            .visible
        )
        XCTAssertEqual(
            LibraryLayoutPolicy.sidebarVisibility(
                width: 1_001, preference: .automatic, current: .visible
            ),
            .visible
        )
    }

    func testExplicitSidebarPreferenceWinsOverAutomaticWidthAdvice() {
        XCTAssertEqual(
            LibraryLayoutPolicy.sidebarVisibility(width: 840, preference: .shown, current: .hidden),
            .visible
        )
        XCTAssertEqual(
            LibraryLayoutPolicy.sidebarVisibility(width: 1_120, preference: .hidden, current: .visible),
            .hidden
        )
    }

    func testTheSidebarListsTheScopesInItsSectionOrder() {
        let prompts = CollectionID()
        let drafts = CollectionID()

        XCTAssertEqual(
            LibrarySidebar.scopes(collections: [prompts, drafts]),
            [.recentClips, .allSnippets, .favorites, .collection(prompts), .collection(drafts), .uncategorized,
             .recentlyDeleted]
        )
        // Without a collection, Unfiled would only repeat All Snippets, so it is not listed.
        XCTAssertEqual(LibrarySidebar.scopes(collections: []), [.recentClips, .allSnippets, .favorites, .recentlyDeleted])
    }

    func testListCommandsMoveAlongTheSidebarAndStopAtItsEnds() {
        let prompts = CollectionID()

        XCTAssertEqual(LibrarySidebar.scope(1, from: .favorites, collections: [prompts]), .collection(prompts))
        XCTAssertEqual(LibrarySidebar.scope(1, from: .collection(prompts), collections: [prompts]), .uncategorized)
        XCTAssertEqual(LibrarySidebar.scope(-1, from: .recentlyDeleted, collections: []), .favorites)
        XCTAssertNil(LibrarySidebar.scope(-1, from: .recentClips, collections: [prompts]))
        XCTAssertNil(LibrarySidebar.scope(1, from: .recentlyDeleted, collections: [prompts]))
    }

    func testAListThatGoesAwayLeavesForTheNearestListStillShown() {
        let prompts = CollectionID()
        let drafts = CollectionID()

        // The collection shown is gone: Unfiled while another collection remains, All Snippets otherwise.
        XCTAssertEqual(LibrarySidebar.scope(replacing: .collection(prompts), collections: [drafts]), .uncategorized)
        XCTAssertEqual(LibrarySidebar.scope(replacing: .collection(prompts), collections: []), .allSnippets)
        // Unfiled hides with the last collection.
        XCTAssertEqual(LibrarySidebar.scope(replacing: .uncategorized, collections: []), .allSnippets)
        // A list still shown stays.
        XCTAssertNil(LibrarySidebar.scope(replacing: .collection(drafts), collections: [drafts]))
        XCTAssertNil(LibrarySidebar.scope(replacing: .uncategorized, collections: [drafts]))
        XCTAssertNil(LibrarySidebar.scope(replacing: .favorites, collections: []))
    }

    func testTheScopeMenusListTheSidebarsSections() {
        let prompts = CollectionID()
        let sections = LibrarySidebar.sections(collections: [(prompts, "Prompts")])

        XCTAssertEqual(sections.map { $0.map(\.title) },
                       [[WorkflowText.value("Recent Clips", "最近记录")],
                        [WorkflowText.value("All Snippets", "全部片段"), WorkflowText.value("Favorites", "收藏")],
                        ["Prompts", WorkflowText.value("Unfiled", "未分类")],
                        [WorkflowText.value("Recently Deleted", "最近删除")]])
        XCTAssertEqual(Array(sections.joined().map(\.scope)), LibrarySidebar.scopes(collections: [prompts]))
        XCTAssertEqual(LibrarySidebar.sections(collections: []).map { $0.map(\.title) },
                       [[WorkflowText.value("Recent Clips", "最近记录")],
                        [WorkflowText.value("All Snippets", "全部片段"), WorkflowText.value("Favorites", "收藏")],
                        [WorkflowText.value("Recently Deleted", "最近删除")]])
    }

    func testRowsSayTheTimeTheirListIsOrderedBy() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let english = Locale(identifier: "en_US")
        func entry(_ facet: ContentFacet, sourceApp: String?, used: Date?) -> LibraryEntry {
            let itemID = ItemID()
            return LibraryEntry(
                id: itemID,
                ref: ContentRef(itemID: itemID, facet: facet, version: ContentVersion(),
                                digest: Data(repeating: 1, count: 32)),
                title: "Synthetic", snippet: nil, lastCopiedAt: now.addingTimeInterval(-7_200), kind: .text,
                isMemo: facet == .memo, sourceApp: sourceApp, lastUsedAt: used
            )
        }
        func time(_ entry: LibraryEntry) -> String { LibraryRowText.time(for: entry, now: now, locale: english) }

        // Clips are listed by their last copy; snippets by their last use, or else when they were made.
        XCTAssertEqual(time(entry(.history, sourceApp: "test.source", used: nil)), "Copied 2 hours ago")
        XCTAssertEqual(time(entry(.memo, sourceApp: nil, used: now.addingTimeInterval(-60))), "Used 1 minute ago")
        XCTAssertEqual(time(entry(.memo, sourceApp: nil, used: nil)), "Created 2 hours ago")
        // A snippet saved from a clip, never used, still sorts by the clip's last copy.
        XCTAssertEqual(time(entry(.memo, sourceApp: "test.source", used: nil)), "Copied 2 hours ago")
    }

    func testRowExcerptsSkipARepeatedTitleAndFallBackToTheNote() {
        func entry(title: String, snippet: String?, note: String = "", kind: ContentKind = .text) -> LibraryEntry {
            let itemID = ItemID()
            return LibraryEntry(
                id: itemID,
                ref: ContentRef(itemID: itemID, facet: .memo, version: ContentVersion(),
                                digest: Data(repeating: 1, count: 32)),
                title: title, snippet: snippet, lastCopiedAt: Date(), kind: kind, isMemo: true, note: note
            )
        }

        XCTAssertEqual(LibraryRowText.excerpt(for: entry(title: "Deploy", snippet: "make deploy")), "make deploy")
        XCTAssertNil(LibraryRowText.excerpt(for: entry(title: "make deploy", snippet: "make deploy ")))
        XCTAssertEqual(LibraryRowText.excerpt(for: entry(title: "make deploy", snippet: "make deploy",
                                                         note: "Run before release")), "Run before release")
        XCTAssertEqual(LibraryRowText.excerpt(for: entry(title: "Copied content", snippet: nil, kind: .image)),
                       "Image content")
    }

    func testALinksRowShowsItsPagesTitleOverItsAddress() {
        func entry(title: String, kind: ContentKind = .url, isMemo: Bool = false) -> LibraryEntry {
            let itemID = ItemID()
            return LibraryEntry(
                id: itemID,
                ref: ContentRef(itemID: itemID, facet: isMemo ? .memo : .history, version: ContentVersion(),
                                digest: Data(repeating: 1, count: 32)),
                title: title, snippet: nil, lastCopiedAt: Date(), kind: kind, isMemo: isMemo
            )
        }
        let address = "https://example.com/article"
        let clip = entry(title: address)
        func shown(_ entry: LibraryEntry, address: String? = address, copied: String? = nil,
                   page: String? = nil) -> [String?] {
            let row = LibraryRowText.link(entry, address: address, copiedTitle: copied, pageTitle: page)
            return [row.title, row.address]
        }

        XCTAssertEqual(shown(clip), [address, nil], "With no title, the address once")
        XCTAssertEqual(shown(clip, page: "Example Article"), ["Example Article", address])
        XCTAssertEqual(shown(clip, copied: "Copied As", page: "Example Article"), ["Copied As", address],
                       "The title it was copied with comes first")
        XCTAssertEqual(shown(clip, page: "  Example\nArticle  "), ["Example Article", address], "On one line")
        XCTAssertEqual(shown(clip, copied: "\u{202E}", page: "Example Article"), ["Example Article", address],
                       "A title with nothing to see gives way")
        // A saved snippet's own title stays; one that is only its address gives way, as a clip's does.
        XCTAssertEqual(shown(entry(title: "Docs", isMemo: true), page: "Example Article"), ["Docs", address])
        XCTAssertEqual(shown(entry(title: address, isMemo: true), page: "Example Article"),
                       ["Example Article", address])
        // Before the address is read, and for anything but a link, the row is as it was.
        XCTAssertEqual(shown(clip, address: nil, page: "Example Article"), [address, nil])
        XCTAssertEqual(shown(entry(title: "Notes", kind: .text), page: "Example Article"), ["Notes", nil])
    }

    func testTheWindowSubtitleElidesALongListNameInTheMiddle() {
        XCTAssertEqual(LibrarySidebar.subtitle("Immediate Scope"), "Immediate Scope")
        let long = LibrarySidebar.subtitle("Group 20 — 很长的中文名称用于验证完整筛选")
        XCTAssertEqual(long, "Group 2…于验证完整筛选")
        XCTAssertEqual(long.count, 15)

        // Only a collection's name, which anyone may make long, is shortened; Keeptide's own lists keep theirs.
        XCTAssertEqual(LibrarySidebar.listSubtitle(for: .recentlyDeleted, named: "Recently Deleted"), "Recently Deleted")
        XCTAssertEqual(LibrarySidebar.listSubtitle(for: .collection(CollectionID()), named: "Group 20 — 很长的中文名称用于验证完整筛选"),
                       long)
    }

    func testTheWindowSubtitleNamesTheChosenList() async throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.makeKeyAndOrderFront(nil)

        let recent = WorkflowText.value("Recent Clips", "最近记录")
        let all = WorkflowText.value("All Snippets", "全部片段")
        try await waitUntilLaidOut(window) { window.subtitle == recent }
        controller.selectNextList(nil)
        try await waitUntilLaidOut(window) { window.subtitle == all }
        XCTAssertEqual(window.title, WorkflowText.value("Keeptide Library", "Keeptide 资料库"))
        controller.selectPreviousList(nil)
        try await waitUntilLaidOut(window) { window.subtitle == recent }
    }

    func testSwiftUIsToolbarBridgeWritesTheListAsTheSubtitleToo() async throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        // SwiftUI's toolbar bridge also writes the window's subtitle, from the view's navigation subtitle, when the
        // view joins the window and as its bars change; on macOS 26 that can come after the controller's write. So
        // the bridge must write the same name: with the controller's write switched off, the subtitle still names the
        // list. (If SwiftUI ever stops writing the subtitle here, this test and the view's subtitle can go.)
        controller.commands.showListTitle = { _ in }
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.makeKeyAndOrderFront(nil)

        let recent = WorkflowText.value("Recent Clips", "最近记录")
        let all = WorkflowText.value("All Snippets", "全部片段")
        try await waitUntilLaidOut(window) { window.subtitle == recent }
        controller.selectNextList(nil)
        try await waitUntilLaidOut(window) { window.subtitle == all }
        XCTAssertEqual(window.title, WorkflowText.value("Keeptide Library", "Keeptide 资料库"))
    }

    func testChooseListPutsTheKeyboardOnTheSidebarWhileItShows() async throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.makeKeyAndOrderFront(nil)
        try await waitUntilLaidOut(window) {
            window.subtitle == WorkflowText.value("Recent Clips", "最近记录")
        }
        window.makeFirstResponder(nil)
        XCTAssertFalse(window.firstResponder is NSOutlineView)

        controller.chooseList(nil)

        try await waitUntilLaidOut(window) { window.firstResponder is NSOutlineView }
    }

    func testChooseListOffersTheListsUnderTheScopeMenuWhileTheSidebarIsHidden() async throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.makeKeyAndOrderFront(nil)
        try await waitUntilLaidOut(window) {
            window.subtitle == WorkflowText.value("Recent Clips", "最近记录")
        }
        XCTAssertNil(controller.listMenuAnchor(), "The sidebar chooses lists while it shows")

        controller.toggleLibrarySidebar(nil)

        try await waitUntilLaidOut(window) { controller.listMenuAnchor() != nil }
        XCTAssertFalse(controller.commands.sidebarIsVisible)
        // Where the help does not reach the toolbar item, the item after the sidebar button is the same menu.
        XCTAssertTrue(controller.listMenuAnchor(byHelp: false) === controller.listMenuAnchor())
        let menu = controller.makeListMenu()
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title),
                       [WorkflowText.value("Recent Clips", "最近记录"),
                        WorkflowText.value("All Snippets", "全部片段"),
                        WorkflowText.value("Favorites", "收藏"),
                        WorkflowText.value("Recently Deleted", "最近删除"), "New Collection…"])
        XCTAssertEqual(menu.items.filter { $0.state == .on }.compactMap { $0.representedObject as? LibraryScope },
                       [.recentClips])
        // The lists share one action; each has its own identifier, or a click found by title lands on the first.
        let lists = menu.items.filter { $0.representedObject is LibraryScope }
        XCTAssertEqual(Set(lists.compactMap(\.identifier)).count, lists.count)

        // Choosing from it chooses the list, as the sidebar would.
        let favorites = try XCTUnwrap(menu.items.first { ($0.representedObject as? LibraryScope) == .favorites })
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex(of: favorites)))
        try await waitUntilLaidOut(window) {
            window.subtitle == WorkflowText.value("Favorites", "收藏")
        }
    }

    func testSearchingAgainFocusesTheSearchFieldItLeft() async throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.makeKeyAndOrderFront(nil)
        try await waitUntilLaidOut(window) {
            window.subtitle == WorkflowText.value("Recent Clips", "最近记录")
        }
        func searchIsFocused() -> Bool {
            guard let editor = window.firstResponder as? NSTextView else { return false }
            return editor.delegate is NSSearchField
        }

        controller.searchLibrary(nil)
        try await waitUntilLaidOut(window) { searchIsFocused() }

        // The keyboard leaves while the search stays open; asking again brings it back.
        window.makeFirstResponder(nil)
        XCTAssertFalse(searchIsFocused())
        controller.searchLibrary(nil)
        try await waitUntilLaidOut(window) { searchIsFocused() }
    }

    func testTheSidebarCannotBeLeftWithoutAList() async throws {
        let controller = LibraryWindowController(
            session: CaptureSession(), autosaveName: nil, setActivationPolicy: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.makeKeyAndOrderFront(nil)
        var sidebar: NSOutlineView?
        try await waitUntilLaidOut(window) {
            window.contentView?.layoutSubtreeIfNeeded()
            // Before the library opens, the sidebar is the window's only outline.
            sidebar = self.views(NSOutlineView.self, in: window.contentView).first
            return sidebar?.selectedRowIndexes.isEmpty == false
                && window.subtitle == WorkflowText.value("Recent Clips", "最近记录")
        }
        let outline = try XCTUnwrap(sidebar)
        let selected = outline.selectedRowIndexes

        outline.deselectAll(nil)

        try await waitUntilLaidOut(window) { outline.selectedRowIndexes == selected }
        XCTAssertEqual(window.subtitle, WorkflowText.value("Recent Clips", "最近记录"))
    }

    func testLibraryEnablesOnlyToolbarSceneBridging() throws {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let content = try XCTUnwrap(controller.contentViewController)
        let hosting = try XCTUnwrap(content.children.first as? NSHostingController<LibraryView>)

        XCTAssertEqual(hosting.sceneBridgingOptions, .toolbars)
        XCTAssertEqual(controller.window?.title, WorkflowText.value("Keeptide Library", "Keeptide 资料库"))
        XCTAssertEqual(controller.window?.contentView?.frame.size, NSSize(width: 1_120, height: 740))
    }

    func testWindowCommandsAreForwardedAsMonotonicRequests() throws {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let commands = controller.commands

        controller.newDocument(nil)
        controller.newDocument(nil)
        controller.saveDocument(nil)
        controller.copyEntireItem(nil)
        controller.searchLibrary(nil)

        XCTAssertEqual(commands.newSnippetRequest, 2)
        XCTAssertEqual(commands.saveRequest, 1)
        XCTAssertEqual(commands.copyRequest, 1)
        XCTAssertEqual(commands.searchRequest, 1)
        XCTAssertEqual(commands.focusGeneration, 3)
        XCTAssertEqual(commands.newSnippetFocusGeneration, 2)
        XCTAssertEqual(controller.window?.contentMinSize, NSSize(width: 840, height: 560))
    }

    func testOpeningAReferenceCarriesTheExactContentIdentity() {
        let controller = LibraryWindowController(session: CaptureSession(), autosaveName: nil)
        let ref = ContentRef(
            itemID: ItemID(), facet: .memo, version: ContentVersion(),
            digest: Data(repeating: 4, count: 32)
        )

        controller.open(ref)

        XCTAssertEqual(controller.commands.openRequest?.ref, ref)
        XCTAssertEqual(controller.commands.openRequest?.generation, 1)
    }

    /// Waits for `condition`, laying the window out before each check: a test host without a display does not run
    /// SwiftUI's updates on its own.
    private func waitUntilLaidOut(_ window: NSWindow, _ condition: () -> Bool) async throws {
        try await SearchTestSupport.waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return condition()
        }
    }

    private func views<View: NSView>(_ type: View.Type, in root: NSView?) -> [View] {
        guard let root else { return [] }
        return ((root as? View).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }
}
