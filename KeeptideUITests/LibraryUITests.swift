import AppKit
import XCTest

/// Native library workflows backed only by a per-test store and named pasteboard.
/// These tests deliberately do not read or write the user's general pasteboard.
@MainActor
final class LibraryUITests: XCTestCase {
    private var sessionID: UUID?
    private var application: XCUIApplication?
    private var host: XCUIApplication?

    override func tearDown() async throws {
        host?.terminate()
        if let sessionID, let application {
            removeTestSession(sessionID, app: application)
        } else {
            application?.terminate()
        }
        self.sessionID = nil
        application = nil
        host = nil
        try await super.tearDown()
    }

    func testNewSnippetCanBeSavedSearchedCopiedAndReopened() {
        continueAfterFailure = false
        let sessionID = UUID()
        let host = launchSystemTestHost(sessionID: sessionID)
        let app = launchKeeptide(sessionID: sessionID, seedSyntheticClips: true)
        let title = "PR08 deployment command \(sessionID.uuidString.prefix(8))"
        let body = "printf 'keeptide-pr08-copy'"

        let library = requireLibrary(in: app)
        app.typeKey("n", modifierFlags: .command)
        let titleEditor = library.descendants(matching: .any)["SnippetTitleEditor"]
        let bodyEditor = library.textViews["SnippetBodyTextView"]
        XCTAssertTrue(titleEditor.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(bodyEditor.waitForExistence(timeout: 5), app.debugDescription)
        replaceText(in: titleEditor, with: title)
        replaceText(in: bodyEditor, with: body)
        bodyEditor.typeKey("s", modifierFlags: .command)

        openAllSnippets(in: app)
        searchLibrary(for: title, in: app)
        let result = app.staticTexts[title].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8), app.debugDescription)
        result.click()

        app.typeKey("c", modifierFlags: [.command, .shift])
        host.activate()
        let inspect = host.buttons["Inspect Synthetic Pasteboard"]
        XCTAssertTrue(inspect.waitForExistence(timeout: 5), host.debugDescription)
        inspect.click()
        let received = host.descendants(matching: .any)["ReceivedSyntheticText"]
        XCTAssertTrue(received.waitForExistence(timeout: 5), host.debugDescription)
        XCTAssertEqual(received.value as? String, body)

        app.terminate()
        app.launch()
        _ = requireLibrary(in: app)
        openAllSnippets(in: app)
        searchLibrary(for: title, in: app)
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testFillTemplateFromLibraryWithoutOpeningAQueue() {
        continueAfterFailure = false
        let id = UUID()
        let host = launchSystemTestHost(sessionID: id)
        let app = launchKeeptide(sessionID: id)
        let library = requireLibrary(in: app)
        app.typeKey("n", modifierFlags: .command)
        let title = library.descendants(matching: .any)["SnippetTitleEditor"]
        let body = library.textViews["SnippetBodyTextView"]
        XCTAssertTrue(body.waitForExistence(timeout: 8))
        replaceText(in: title, with: "Meeting recap")
        replaceText(in: body, with: "{{Name}} / {{Name}}")

        let picker = library.popUpButtons["SnippetKindPicker"]
        if !picker.exists { library.buttons["ToggleInspector"].click() }
        XCTAssertTrue(picker.waitForExistence(timeout: 5), app.debugDescription)
        picker.click()
        let englishTemplateKind = picker.menuItems["Prompt Template"]
        let chineseTemplateKind = picker.menuItems["Prompt 模板"]
        let templateKind = englishTemplateKind.exists ? englishTemplateKind : chineseTemplateKind
        XCTAssertTrue(templateKind.waitForExistence(timeout: 5), app.debugDescription)
        templateKind.click()
        app.typeKey("s", modifierFlags: .command)
        let fill = library.buttons["FillPromptTemplate"]
        XCTAssertTrue(fill.waitForExistence(timeout: 8), app.debugDescription)
        fill.click()
        let form = library.sheets.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 8), app.debugDescription)
        let field = form.textViews["PromptTemplateField.Name"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), app.debugDescription)
        field.click()
        field.typeText("Ada")
        let previewToggle = form.descendants(matching: .any)["PromptTemplatePreviewToggle"].firstMatch
        XCTAssertTrue(previewToggle.waitForExistence(timeout: 5), app.debugDescription)
        let collapsedHeight = form.frame.height
        previewToggle.click()
        let preview = form.textViews["PromptTemplatePreview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(preview.value as? String, "Ada / Ada")
        let grew = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            form.frame.height > collapsedHeight + 80
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [grew], timeout: 4), .completed)
        previewToggle.click()
        let collapsed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(form.frame.height - collapsedHeight) < 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 4), .completed)
        let copy = form.buttons["PromptTemplatePrimaryAction"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(["Copy", "复制"].contains(copy.label), copy.label)
        copy.click()

        host.activate()
        host.buttons["Inspect Synthetic Pasteboard"].click()
        let result = host.descendants(matching: .any)["ReceivedSyntheticText"]
        XCTAssertEqual(result.value as? String, "Ada / Ada")
        app.activate()
        fill.click()
        let reopenedForm = library.sheets.firstMatch
        XCTAssertTrue(reopenedForm.waitForExistence(timeout: 8), app.debugDescription)
        let reopenedField = reopenedForm.textViews["PromptTemplateField.Name"].firstMatch
        XCTAssertTrue(reopenedField.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(reopenedField.value as? String, "")
    }

    func testValidFieldsInATextSnippetOfferOneClickTemplateConversion() {
        continueAfterFailure = false
        let id = UUID()
        let app = launchKeeptide(sessionID: id)
        let library = requireLibrary(in: app)
        app.typeKey("n", modifierFlags: .command)
        let body = library.textViews["SnippetBodyTextView"]
        XCTAssertTrue(body.waitForExistence(timeout: 8), app.debugDescription)
        replaceText(in: body, with: "Look up {{ticket number}}")

        let plainBodyFrame = body.frame
        let convert = library.links["UseAsPromptTemplate"]
        XCTAssertTrue(convert.waitForExistence(timeout: 5), app.debugDescription)
        convert.click()

        XCTAssertTrue(convert.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(library.descendants(matching: .any)["InsertTemplateField"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(body.value as? String, "Look up {{ticket number}}")
        XCTAssertEqual(body.frame.minX, plainBodyFrame.minX, accuracy: 1)
        XCTAssertEqual(body.frame.minY, plainBodyFrame.minY, accuracy: 1)
        XCTAssertEqual(body.frame.height, plainBodyFrame.height, accuracy: 1)
        XCTAssertTrue(library.buttons["SnippetMetadata"].exists)
        let fill = library.buttons["FillPromptTemplate"]
        XCTAssertTrue(fill.waitForExistence(timeout: 8), app.debugDescription)
        fill.click()
        XCTAssertTrue(
            library.sheets.firstMatch.textViews["PromptTemplateField.ticket number"].firstMatch
                .waitForExistence(timeout: 8),
            app.debugDescription
        )
    }

    func testSixFieldTemplateKeepsTabFocusedFieldsVisible() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID())
        let library = requireLibrary(in: app)
        app.typeKey("n", modifierFlags: .command)
        let body = library.textViews["SnippetBodyTextView"]
        XCTAssertTrue(body.waitForExistence(timeout: 8), app.debugDescription)
        let fieldNames = ["One", "Two", "Three", "Four", "Five", "Six"]
        replaceText(in: body, with: fieldNames.map { "{{\($0)}}" }.joined(separator: "\n"))

        let convert = library.links["UseAsPromptTemplate"]
        XCTAssertTrue(convert.waitForExistence(timeout: 5), app.debugDescription)
        convert.click()
        let fill = library.buttons["FillPromptTemplate"]
        XCTAssertTrue(fill.waitForExistence(timeout: 8), app.debugDescription)
        fill.click()

        let form = library.sheets.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 8), app.debugDescription)
        func field(_ name: String) -> XCUIElement {
            form.textViews["PromptTemplateField.\(name)"].firstMatch
        }
        func requireFocusedAndVisible(_ name: String) {
            let current = field(name)
            XCTAssertTrue(current.waitForExistence(timeout: 5), app.debugDescription)
            let focused = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "hasKeyboardFocus == true"),
                object: current
            )
            XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed,
                           "Tab must focus field \(name).")
            XCTAssertTrue(current.frame.intersects(form.frame),
                          "The focused field \(name) must be scrolled into the visible form.")
            XCTAssertTrue(current.isHittable,
                          "The focused field \(name) must remain available to pointer and VoiceOver users.")
        }

        requireFocusedAndVisible("One")
        for name in fieldNames.dropFirst() {
            app.typeKey(.tab, modifierFlags: [])
            requireFocusedAndVisible(name)
        }
        app.typeKey(.tab, modifierFlags: .shift)
        requireFocusedAndVisible("Five")
    }

    func testRecentHistoryCanBeSavedAsAnEditableSnippet() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true)
        let library = requireLibrary(in: app)
        let capture = app.staticTexts["Synthetic alpha note"].firstMatch
        XCTAssertTrue(capture.waitForExistence(timeout: 8), app.debugDescription)
        capture.click()

        // The toolbar's items stay put; what the selection allows is enabled.
        let saveAsSnippet = library.buttons["SaveHistoryAsSnippet"]
        XCTAssertTrue(saveAsSnippet.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(library.buttons["CopyLibraryItem"].exists)
        waitUntil(saveAsSnippet, isEnabled: true)
        saveAsSnippet.click()

        // Saved: the clip's item is a snippet now, and the save is undone from the Edit menu.
        waitUntil(saveAsSnippet, isEnabled: false)
        XCTAssertTrue(app.staticTexts["Saved to Snippets"].firstMatch.waitForExistence(timeout: 5),
                      app.debugDescription)
        app.menuBars.menuBarItems["Edit"].click()
        let undoSave = app.menuItems["Undo Save as Snippet"]
        XCTAssertTrue(undoSave.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(undoSave.isEnabled, app.debugDescription)
        undoSave.click()
        waitUntil(saveAsSnippet, isEnabled: true)

        saveAsSnippet.click()
        waitUntil(saveAsSnippet, isEnabled: false)
        let titleEditor = library.descendants(matching: .any)["SnippetTitleEditor"]
        let revisedTitle = "Saved synthetic alpha"
        replaceText(in: titleEditor, with: revisedTitle)
        app.typeKey("s", modifierFlags: .command)

        openAllSnippets(in: app)
        searchLibrary(for: revisedTitle, in: app)
        XCTAssertTrue(app.staticTexts[revisedTitle].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testExtractTextShowsTheTextBesideTheImageAndEscapeInTheListClosesIt() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true, fakesTextRecognition: true)
        _ = requireLibrary(in: app)
        let image = app.staticTexts["Image content"].firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 8), app.debugDescription)
        image.click()

        // ⇧⌘T, Item › Extract Text: the text in the image beside it, recognized as quick access recognizes it.
        app.typeKey("t", modifierFlags: [.command, .shift])
        let column = app.descendants(matching: .any)["LibraryTextInImage"]
        XCTAssertTrue(column.waitForExistence(timeout: 8), app.debugDescription)
        let text = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Synthetic text in image"))
            .firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 8), app.debugDescription)
        waitUntil(app.buttons["LibrarySaveText"], isEnabled: true)

        // The list still has the keyboard: Escape there closes the column, and the image stays.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(column.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(image.exists, app.debugDescription)
    }

    func testTranslateShowsATranslationBesideTheTextAndEscapeInTheListClosesIt() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true)
        _ = requireLibrary(in: app)
        let note = app.staticTexts["Synthetic alpha note"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 8), app.debugDescription)
        note.click()

        // ⌘T, Item › Translate: the translation beside the text, under the name of its language, which is its menu.
        app.typeKey("t", modifierFlags: .command)
        let column = app.descendants(matching: .any)["LibraryTranslation"]
        XCTAssertTrue(column.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any)["LibraryTranslationLanguage"].exists, app.debugDescription)

        // The list still has the keyboard: Escape there closes the column, and the text stays.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(column.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(note.exists, app.debugDescription)
    }

    func testFavoriteOnAClipSavesItFirst() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true)
        _ = requireLibrary(in: app)
        let title = "Synthetic alpha note"
        let capture = app.staticTexts[title].firstMatch
        XCTAssertTrue(capture.waitForExistence(timeout: 8), app.debugDescription)
        capture.click()

        // ⌘D on a clip saves it as a snippet that is a favorite, and says both.
        app.typeKey("d", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Saved as Snippet · Added to Favorites"].firstMatch.waitForExistence(timeout: 8),
                      app.debugDescription)
        sidebarRow("Favorites", in: app).click()
        waitForList("Favorites", in: app)
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testCommandDeleteMovesTheSelectionToRecentlyDeleted() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true)
        _ = requireLibrary(in: app)
        let title = "Synthetic alpha note"
        let capture = app.staticTexts[title].firstMatch
        XCTAssertTrue(capture.waitForExistence(timeout: 8), app.debugDescription)
        capture.click()

        // The list has the keyboard, so ⌘⌫ moves the clip, not text.
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(capture.waitForNonExistence(timeout: 8), app.debugDescription)
        sidebarRow("Recently Deleted", in: app).click()
        waitForList("Recently Deleted", in: app)
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testRecentClipCanMoveToRecentlyDeletedAndBeRestored() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true)
        _ = requireLibrary(in: app)
        let title = "Synthetic alpha note"
        let capture = app.staticTexts[title].firstMatch
        XCTAssertTrue(capture.waitForExistence(timeout: 8), app.debugDescription)

        capture.rightClick()
        let remove = contextMenuItem("Move to Recently Deleted", in: app)
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        remove.click()

        let deletedScope = sidebarRow("Recently Deleted", in: app)
        XCTAssertTrue(deletedScope.waitForExistence(timeout: 8), app.debugDescription)
        deletedScope.click()
        let deleted = app.staticTexts[title].firstMatch
        XCTAssertTrue(deleted.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(deletedLine(endingWith: "Clip", in: app).exists, app.debugDescription)

        // Recover acts on the selected row, from the toolbar.
        deleted.click()
        let restore = app.buttons["RestoreDeletedItem"].firstMatch
        XCTAssertTrue(restore.waitForExistence(timeout: 5), app.debugDescription)
        waitUntil(restore, isEnabled: true)
        restore.click()
        XCTAssertTrue(deleted.waitForNonExistence(timeout: 8), app.debugDescription)
    }

    func testRecoverRestoresOnlyTheSelectedFacet() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true)
        let library = requireLibrary(in: app)
        let title = "Synthetic alpha note"
        let clip = app.staticTexts[title].firstMatch
        XCTAssertTrue(clip.waitForExistence(timeout: 8), app.debugDescription)
        clip.click()

        // One item, two deleted facets: its snippet and its clip.
        let save = library.buttons["SaveHistoryAsSnippet"]
        waitUntil(save, isEnabled: true)
        save.click()
        waitUntil(save, isEnabled: false)
        sidebarRow("All Snippets", in: app).click()
        waitForList("All Snippets", in: app)
        let snippet = app.staticTexts[title].firstMatch
        XCTAssertTrue(snippet.waitForExistence(timeout: 8), app.debugDescription)
        snippet.click()
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(snippet.waitForNonExistence(timeout: 8), app.debugDescription)
        sidebarRow("Recent Clips", in: app).click()
        waitForList("Recent Clips", in: app)
        XCTAssertTrue(clip.waitForExistence(timeout: 8), app.debugDescription)
        clip.click()
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(clip.waitForNonExistence(timeout: 8), app.debugDescription)

        // Each has its own row; Recover brings back only the one selected.
        sidebarRow("Recently Deleted", in: app).click()
        waitForList("Recently Deleted", in: app)
        let snippetRow = deletedLine(endingWith: "Snippet", in: app)
        let clipRow = deletedLine(endingWith: "Clip", in: app)
        XCTAssertTrue(snippetRow.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(clipRow.waitForExistence(timeout: 8), app.debugDescription)
        snippetRow.click()
        let recover = library.buttons["RestoreDeletedItem"]
        waitUntil(recover, isEnabled: true)
        recover.click()
        XCTAssertTrue(snippetRow.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(clipRow.exists, app.debugDescription)
        sidebarRow("All Snippets", in: app).click()
        waitForList("All Snippets", in: app)
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testFindInNoteAndLibrarySearchUseDistinctShortcuts() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID())
        let library = requireLibrary(in: app)
        app.typeKey("n", modifierFlags: .command)
        let bodyEditor = library.textViews["SnippetBodyTextView"]
        XCTAssertTrue(bodyEditor.waitForExistence(timeout: 5), app.debugDescription)
        replaceText(in: bodyEditor, with: "alpha native-needle omega")

        bodyEditor.typeKey("f", modifierFlags: .command)
        let localFindField = app.searchFields["Find"].firstMatch
        XCTAssertTrue(localFindField.waitForExistence(timeout: 5), app.debugDescription)
        localFindField.typeText("native-needle")
        localFindField.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(localFindField.waitForNonExistence(timeout: 5))

        app.typeKey("f", modifierFlags: [.command, .shift])
        let librarySearch = librarySearchField(in: library)
        XCTAssertTrue(librarySearch.waitForExistence(timeout: 5), app.debugDescription)
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        expectation(for: focused, evaluatedWith: librarySearch)
        waitForExpectations(timeout: 5)
        librarySearch.typeText("a distinct library query")
        XCTAssertEqual(librarySearch.value as? String, "a distinct library query")
        librarySearch.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(librarySearch.value as? String, "")
        librarySearch.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(library.descendants(matching: .any)["LibrarySearchScope"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(librarySearch.exists)
    }

    func testInspectorSeparatorKeepsSearchAndItsToggleOnOppositeSides() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID())
        let library = requireLibrary(in: app)
        app.typeKey("n", modifierFlags: .command)
        let body = library.textViews["SnippetBodyTextView"]
        XCTAssertTrue(body.waitForExistence(timeout: 5), app.debugDescription)
        replaceText(in: body, with: "Synthetic text for inspector layout")
        body.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(library.buttons["RenameLibrarySnippet"].waitForExistence(timeout: 5), app.debugDescription)
        app.typeKey("f", modifierFlags: [.command, .shift])
        let search = librarySearchField(in: library)
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)

        let closedToggle = library.buttons["ToggleInspector"]
        XCTAssertTrue(closedToggle.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(library.buttons.matching(identifier: "ToggleInspector").count, 1)
        closedToggle.click()
        let inspector = library.descendants(matching: .any)["LibraryInspector"].firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), app.debugDescription)
        let openToggles = library.buttons.matching(identifier: "ToggleInspector")
        let settlesToOneToggle = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in (object as? XCUIElementQuery)?.count == 1 },
            object: openToggles
        )
        XCTAssertEqual(XCTWaiter.wait(for: [settlesToOneToggle], timeout: 5), .completed)
        let openToggle = openToggles.firstMatch

        XCTAssertLessThanOrEqual(search.frame.maxX, inspector.frame.minX + 1,
                                 "The inspector separator must not pass through the search field.")
        XCTAssertGreaterThanOrEqual(openToggle.frame.midX, inspector.frame.minX,
                                    "The open inspector must own its toolbar toggle.")
        let actionBar = library.descendants(matching: .any)["LibraryItemActionBar"].firstMatch
        XCTAssertTrue(actionBar.waitForExistence(timeout: 5), app.debugDescription)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Library inspector toolbar alignment"
        attachment.lifetime = .keepAlways
        add(attachment)
        for identifier in [
            "RenameLibrarySnippet", "CopyLibraryItem", "SaveHistoryAsSnippet",
            "SnippetFavoriteToggle", "CollectionMenu", "TranslateLibraryItem"
        ] {
            let control = library.descendants(matching: .any)[identifier].firstMatch
            XCTAssertTrue(control.waitForExistence(timeout: 5), "\(identifier): \(app.debugDescription)")
            XCTAssertLessThanOrEqual(control.frame.maxX, inspector.frame.minX + 1,
                                     "\(identifier) must remain wholly left of the inspector separator.")
        }
        openToggle.click()
        XCTAssertTrue(inspector.waitForNonExistence(timeout: 5), app.debugDescription)
        let restoredClosedToggle = library.buttons.matching(identifier: "ToggleInspector")
        XCTAssertEqual(restoredClosedToggle.count, 1)
        restoredClosedToggle.firstMatch.click()
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testSearchWorksInRecentlyDeleted() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID(), seedSyntheticClips: true)
        let library = requireLibrary(in: app)
        let title = "Synthetic alpha note"
        let capture = app.staticTexts[title].firstMatch
        XCTAssertTrue(capture.waitForExistence(timeout: 8), app.debugDescription)
        capture.rightClick()
        let remove = contextMenuItem("Move to Recently Deleted", in: app)
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        remove.click()
        let deletedScope = sidebarRow("Recently Deleted", in: app)
        XCTAssertTrue(deletedScope.waitForExistence(timeout: 8), app.debugDescription)
        deletedScope.click()
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 8), app.debugDescription)

        // The same search field looks through deleted titles, and says so.
        app.typeKey("f", modifierFlags: [.command, .shift])
        let search = librarySearchField(in: library)
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(search.placeholderValue, "Search Recently Deleted by Title")
        replaceText(in: search, with: "alpha")
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 5), app.debugDescription)

        // All Content never includes deleted items: no scope bar, and an empty result offers no wider search.
        XCTAssertFalse(app.descendants(matching: .any)["All Content"].exists, app.debugDescription)
        replaceText(in: search, with: "no deleted title like this")
        let empty = app.descendants(matching: .any)["RecentlyDeletedEmptyState"]
        XCTAssertTrue(empty.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["Search All Content"].exists, app.debugDescription)
    }

    func testClosingLibraryFlushesTheCurrentSnippetBeforeReopening() {
        continueAfterFailure = false
        let app = launchKeeptide(sessionID: UUID())
        let library = requireLibrary(in: app)
        let title = "Close flush \(UUID().uuidString.prefix(8))"
        app.typeKey("n", modifierFlags: .command)
        let titleEditor = library.descendants(matching: .any)["SnippetTitleEditor"]
        let bodyEditor = library.textViews["SnippetBodyTextView"]
        XCTAssertTrue(titleEditor.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(bodyEditor.waitForExistence(timeout: 5), app.debugDescription)
        replaceText(in: titleEditor, with: title)
        replaceText(in: bodyEditor, with: "content flushed by prepareToClose")

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(library.waitForNonExistence(timeout: 8), app.debugDescription)
        let statusItem = app.menuBars.statusItems["Keeptide"]
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5), app.debugDescription)
        statusItem.click()
        let openLibrary = app.menuItems["Open Library"]
        XCTAssertTrue(openLibrary.waitForExistence(timeout: 5), app.debugDescription)
        openLibrary.click()

        _ = requireLibrary(in: app)
        openAllSnippets(in: app)
        searchLibrary(for: title, in: app)
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testShowInLibraryHighlightsTheSnippet() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let sessionID = UUID()
        app.launchArguments = ["--ui-testing", "--disable-global-hotkey", "--show-quick-access",
                               "--capture-test-session", sessionID.uuidString, "--seed-synthetic-clips",
                               "--seed-synthetic-snippets"]
        self.sessionID = sessionID
        application = app
        app.launch()

        // Quick access lists Prompts, whose one snippet is selected; ⌘E shows it in the library.
        let snippets = app.radioButtons["Snippets"]
        XCTAssertTrue(snippets.waitForExistence(timeout: 8), app.debugDescription)
        snippets.click()
        let prompts = app.radioButtons["Prompts"]
        XCTAssertTrue(prompts.waitForExistence(timeout: 5), app.debugDescription)
        prompts.click()
        let title = "Summarize meeting notes"
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", title)).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 8), app.debugDescription)
        app.searchFields["Quick access query"].typeKey("e", modifierFlags: .command)

        // The sidebar selects Prompts and the list selects the snippet, together, and the editor shows it.
        let library = app.windows["KeeptideLibraryWindow"]
        XCTAssertTrue(library.waitForExistence(timeout: 8), app.debugDescription)
        let named = { (name: String) in NSPredicate(format: "label == %@ OR value == %@", name, name) }
        let chosenList = library.descendants(matching: .outline)["LibrarySidebar"].outlineRows
            .matching(NSPredicate(format: "selected == true")).containing(named("Prompts")).firstMatch
        XCTAssertTrue(chosenList.waitForExistence(timeout: 8), app.debugDescription)
        let chosenRow = app.descendants(matching: .any)["SnippetList"].descendants(matching: .any)
            .matching(NSPredicate(format: "selected == true")).containing(named(title)).firstMatch
        XCTAssertTrue(chosenRow.waitForExistence(timeout: 8), app.debugDescription)
        let titleField = app.textFields["SnippetTitleEditor"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(titleField.value as? String, title, app.debugDescription)
    }

    // MARK: - Isolated launch and interaction helpers

    private func launchKeeptide(sessionID: UUID, seedSyntheticClips: Bool = false,
                                fakesTextRecognition: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        var arguments = [
            "--ui-testing",
            "--disable-global-hotkey",
            "--show-library",
            "--capture-test-session",
            sessionID.uuidString,
        ]
        if seedSyntheticClips { arguments.append("--seed-synthetic-clips") }
        // Text in images is recognized by a stand-in that finds the same synthetic text in every image.
        if fakesTextRecognition { arguments.append("--fake-text-recognition") }
        app.launchArguments = arguments
        self.sessionID = sessionID
        application = app
        app.launch()
        return app
    }

    private func launchSystemTestHost(sessionID: UUID) -> XCUIApplication {
        let hostURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("KeeptideSystemTestHost.app")
        let host = XCUIApplication(url: hostURL)
        host.launchArguments = ["--capture-test-session", sessionID.uuidString]
        self.host = host
        host.launch()
        return host
    }

    @discardableResult
    private func requireLibrary(in app: XCUIApplication) -> XCUIElement {
        app.activate()
        let library = app.windows["KeeptideLibraryWindow"]
        XCTAssertTrue(library.waitForExistence(timeout: 8), app.debugDescription)
        let initialized = library.buttons["NewSnippet"]
        XCTAssertTrue(initialized.waitForExistence(timeout: 8), app.debugDescription)
        let enabled = NSPredicate(format: "enabled == true")
        expectation(for: enabled, evaluatedWith: initialized)
        waitForExpectations(timeout: 8)
        return library
    }

    private func openAllSnippets(in app: XCUIApplication) {
        let section = sidebarRow("All Snippets", in: app)
        XCTAssertTrue(section.waitForExistence(timeout: 5), app.debugDescription)
        section.click()
    }

    /// A Recently Deleted row's line under its title, "Deleted … · Clip" or "Deleted … · Snippet".
    private func deletedLine(endingWith facet: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@ AND value CONTAINS %@",
                                             "Deleted ", " · \(facet)")).firstMatch
    }

    /// A context menu's item. The Item menu in the menu bar repeats some of their titles; its items carry identifiers
    /// starting with "ItemMenu-".
    private func contextMenuItem(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.menuItems.matching(NSPredicate(format: "title == %@ AND NOT (identifier BEGINSWITH %@)",
                                           title, "ItemMenu-")).firstMatch
    }

    /// The window's title ends with the list's name once the list shows.
    private func waitForList(_ name: String, in app: XCUIApplication) {
        expectation(for: NSPredicate(format: "title ENDSWITH %@", name),
                    evaluatedWith: app.windows["KeeptideLibraryWindow"])
        waitForExpectations(timeout: 8)
    }

    private func waitUntil(_ element: XCUIElement, isEnabled: Bool) {
        expectation(for: NSPredicate(format: "enabled == %@", NSNumber(value: isEnabled)), evaluatedWith: element)
        waitForExpectations(timeout: 8)
    }

    /// A list in the sidebar. The window's subtitle repeats the chosen list's name, so the sidebar is named.
    private func sidebarRow(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.windows["KeeptideLibraryWindow"].descendants(matching: .outline)["LibrarySidebar"].staticTexts
            .matching(NSPredicate(format: "label == %@ OR value == %@", name, name))
            .firstMatch
    }

    private func searchLibrary(for query: String, in app: XCUIApplication) {
        app.typeKey("f", modifierFlags: [.command, .shift])
        let field = librarySearchField(in: app.windows["KeeptideLibraryWindow"])
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        replaceText(in: field, with: query)
    }

    /// The system search field in the toolbar. Its prompt names the list, unlike the editor's find bar ("Find").
    private func librarySearchField(in library: XCUIElement) -> XCUIElement {
        library.searchFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH %@", "Search")).firstMatch
    }

    private func replaceText(in element: XCUIElement, with value: String) {
        element.click()
        let focused = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: element
        )
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed,
                       "The intended native editor must own keyboard input before replacing text.")
        element.typeKey("a", modifierFlags: .command)
        element.typeText(value)
    }

    private func removeTestSession(_ sessionID: UUID, app: XCUIApplication) {
        app.terminate()
        app.launchArguments = [
            "--ui-testing",
            "--disable-global-hotkey",
            "--show-library",
            "--capture-test-session",
            sessionID.uuidString,
            "--cleanup-capture-test-session",
        ]
        app.launch()
        defer { app.terminate() }
        let status = app.descendants(matching: .any)["CaptureStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 8), app.debugDescription)
        let removed = NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@",
            "Test session removed",
            "Test session removed"
        )
        expectation(for: removed, evaluatedWith: status)
        waitForExpectations(timeout: 8)
    }
}
