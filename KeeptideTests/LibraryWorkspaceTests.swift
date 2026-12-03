import AppKit
import XCTest
@testable import Keeptide

@MainActor
final class LibraryWorkspaceTests: XCTestCase {
    func testPromptTemplatePasteHidesItsFormImmediatelyBeforePostingCommandV() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        let ref = try await library.create(MemoDraft(
            title: "Greeting", body: "Hello {{name}}", kind: .promptTemplate
        ))
        let identity = try await harness.controller.identity()
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let fake = FakeDirectPasteSystem()
        var formWasHidden = false
        fake.onSend = { XCTAssertTrue(formWasHidden) }
        let paste = PasteService(
            pasteboard: board,
            read: { try await ContentRepository(controller: harness.controller).read($0) },
            recordUse: { _ in }, didWrite: { _ in }, system: fake.system,
            validateTemplate: { _ in true }
        )
        let coordinator = TemplateUseCoordinator(library: library, paste: paste)

        await coordinator.begin(
            ref: ref, expecting: identity, session: paste.beginSession(target: .textEdit), delivery: .paste
        )
        coordinator.prepareForDelivery = { formWasHidden = true }
        coordinator.setValue("Ada", for: "name")
        await coordinator.submit()

        XCTAssertTrue(formWasHidden)
        XCTAssertEqual(fake.sent, [9])
        XCTAssertEqual(coordinator.phase, .finished(.dispatched(.textEdit)))
    }

    func testPromptTemplateTerminalReviewKeepsFormVisibleUntilConfirmed() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        let ref = try await library.create(MemoDraft(
            title: "Command", body: "echo {{value}}\necho done", kind: .promptTemplate
        ))
        let identity = try await harness.controller.identity()
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let paste = PasteService(
            pasteboard: board,
            read: { try await ContentRepository(controller: harness.controller).read($0) },
            recordUse: { _ in }, didWrite: { _ in }, system: fake.system,
            validateTemplate: { _ in true }
        )
        let coordinator = TemplateUseCoordinator(library: library, paste: paste)
        var hideCount = 0

        await coordinator.begin(
            ref: ref, expecting: identity, session: paste.beginSession(target: .terminal), delivery: .paste
        )
        coordinator.prepareForDelivery = { hideCount += 1 }
        coordinator.presentationReturnIsDown = { false }
        coordinator.setValue("one", for: "value")
        await coordinator.submit()
        guard case .confirming = coordinator.phase else {
            return XCTFail("Terminal template text must remain available for confirmation")
        }
        XCTAssertEqual(hideCount, 0)

        await coordinator.confirm()
        XCTAssertEqual(hideCount, 1)
        XCTAssertEqual(fake.sent, [9])
    }

    func testPromptTemplatePasteChecksReturnBeforeHidingOrSending() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        let ref = try await library.create(MemoDraft(
            title: "Command", body: "echo {{value}}", kind: .promptTemplate
        ))
        let identity = try await harness.controller.identity()
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let paste = PasteService(
            pasteboard: board,
            read: { try await ContentRepository(controller: harness.controller).read($0) },
            recordUse: { _ in }, didWrite: { _ in }, system: fake.system,
            validateTemplate: { _ in true }
        )
        let coordinator = TemplateUseCoordinator(library: library, paste: paste)
        var hideCount = 0

        await coordinator.begin(
            ref: ref, expecting: identity, session: paste.beginSession(target: .terminal), delivery: .paste,
            returnIsDown: { true }
        )
        coordinator.prepareForDelivery = { hideCount += 1 }
        coordinator.setValue("held", for: "value")
        await coordinator.submit()

        XCTAssertEqual(coordinator.phase, .finished(.copiedInstead(.returnHeld)))
        XCTAssertEqual(hideCount, 0)
        XCTAssertEqual(fake.sent, [])
    }

    func testScopedTemplateCancellationOnlyCancelsTheOwningQueueUse() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        let ref = try await library.create(MemoDraft(
            title: "Scoped", body: "Use {{secret}}", kind: .promptTemplate
        ))
        let identity = try await harness.controller.identity()
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let paste = PasteService(
            pasteboard: board,
            read: { try await ContentRepository(controller: harness.controller).read($0) },
            recordUse: { _ in }, didWrite: { _ in }, validateTemplate: { _ in true }
        )
        let coordinator = TemplateUseCoordinator(library: library, paste: paste)
        let owner = UUID()
        let otherOwner = UUID()

        await coordinator.begin(
            ref: ref, expecting: identity, session: paste.beginSession(), delivery: .copy,
            scope: .pasteQueue(useID: owner)
        )
        coordinator.setValue("temporary", for: "secret")
        XCTAssertFalse(coordinator.cancel(scope: .pasteQueue(useID: otherOwner)))
        XCTAssertEqual(coordinator.values["secret"], "temporary")
        XCTAssertTrue(coordinator.cancel(scope: .pasteQueue(useID: owner)))
        XCTAssertEqual(coordinator.phase, .idle)
        XCTAssertEqual(coordinator.values, [:])

        await coordinator.begin(
            ref: ref, expecting: identity, session: paste.beginSession(), delivery: .copy
        )
        coordinator.setValue("independent", for: "secret")
        XCTAssertFalse(coordinator.cancel(scope: .pasteQueue(useID: owner)))
        XCTAssertEqual(coordinator.values["secret"], "independent")
        coordinator.cancel()
    }

    func testPromptTemplatePinnedGenerationCannotBeRevivedAfterSelectionChanges() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        let ref = try await library.create(MemoDraft(
            title: "Pinned", body: "Use {{value}}", kind: .promptTemplate
        ))
        let identity = try await harness.controller.identity()
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let paste = PasteService(
            pasteboard: board,
            read: { try await ContentRepository(controller: harness.controller).read($0) },
            recordUse: { _ in }, didWrite: { _ in }, validateTemplate: { _ in true }
        )
        let session = paste.beginSession()
        let generation = session.advanceQueryGeneration()
        let coordinator = TemplateUseCoordinator(library: library, paste: paste)
        var completions: [PasteOutcome?] = []
        await coordinator.begin(
            ref: ref, expecting: identity, session: session, delivery: .copy,
            expectedGeneration: generation, completion: { completions.append($0) }
        )
        coordinator.setValue("old selection", for: "value")
        _ = session.advanceQueryGeneration()

        await coordinator.submit()

        guard case .failed(let message) = coordinator.phase else {
            return XCTFail("A stale form must fail instead of allocating a fresh generation")
        }
        XCTAssertTrue(message.contains("no longer current"))
        XCTAssertNil(board.string(forType: .string))
        XCTAssertTrue(completions.isEmpty)
        coordinator.cancel()
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions[0])
    }

    func testPromptTemplateCoordinatorUsesARealLibraryCancelsSecretsAndConfirmsFinalTerminalTextOnce() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        let ref = try await library.create(MemoDraft(
            title: "Summarize", body: "Summarize:\n{{material}}", kind: .promptTemplate
        ))
        let identity = try await harness.controller.identity()
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let usage = LocalUsageStore(controller: harness.controller)
        let paste = PasteService(
            pasteboard: board,
            read: { try await ContentRepository(controller: harness.controller).read($0) },
            recordUse: { try await usage.record($0) },
            didWrite: { _ in },
            validateTemplate: { use in
                guard let snapshot = try await library.readTemplate(
                    use.source, expecting: identity, memoFingerprint: use.memoFingerprint
                ) else { return false }
                return try snapshot.template.render(values: use.values) == use.text
            }
        )

        let cancelled = TemplateUseCoordinator(library: library, paste: paste)
        var cancellation: [PasteOutcome?] = []
        await cancelled.begin(
            ref: ref, expecting: identity, session: paste.beginSession(), delivery: .copy,
            completion: { cancellation.append($0) }
        )
        cancelled.setValue("temporary secret", for: "material")
        cancelled.cancel()
        XCTAssertEqual(cancelled.phase, TemplateUseCoordinator.Phase.idle)
        XCTAssertEqual(cancelled.values, [:])
        XCTAssertEqual(cancelled.preview, "")
        XCTAssertEqual(cancellation.count, 1)
        XCTAssertNil(cancellation[0])

        let target = PasteTarget(processIdentifier: 42, bundleIdentifier: "com.apple.Terminal",
                                 name: "Terminal", windowNumber: 7)
        let coordinator = TemplateUseCoordinator(library: library, paste: paste)
        var completions: [PasteOutcome?] = []
        await coordinator.begin(
            ref: ref, expecting: identity, session: paste.beginSession(target: target), delivery: .copy,
            completion: { completions.append($0) }
        )
        coordinator.setValue("first\nsecond", for: "material")
        await coordinator.submit()
        guard case .confirming(let review) = coordinator.phase else {
            return XCTFail("The final multiline terminal text must require confirmation")
        }
        XCTAssertEqual(review.command.text, "Summarize:\nfirst\nsecond")
        XCTAssertNil(board.string(forType: .string))

        await coordinator.confirm()
        XCTAssertEqual(coordinator.phase, TemplateUseCoordinator.Phase.finished(.copied))
        XCTAssertEqual(board.string(forType: .string), "Summarize:\nfirst\nsecond")
        XCTAssertEqual(completions, [.copied])
        let writtenChangeCount = board.changeCount
        await coordinator.confirm()
        XCTAssertEqual(board.changeCount, writtenChangeCount)
        try await SearchTestSupport.waitUntil {
            try await usage.summaries(for: [ref]).first?.useCount == 1
        }
    }

    func testBodyEditIntentReturnsToCleanWhenTextIsUndoneToCommittedBody() {
        let identity = StoreIdentity(storeID: UUID(), generation: UUID())
        let itemID = ItemID()
        let ref = ContentRef(itemID: itemID, facet: .memo, version: ContentVersion(),
                             digest: Data(repeating: 1, count: ContentDigest.byteCount))
        let session = MemoEditorSession(
            itemID: itemID, ref: ref, isReadOnly: false, title: "Before", body: "source", note: "",
            kind: .plainText, storeIdentity: identity, baseMemoFingerprint: Data(repeating: 2, count: 32)
        )

        XCTAssertFalse(session.bodyWasEdited)
        session.setBody("changed", isComposing: false)
        XCTAssertTrue(session.bodyWasEdited)
        session.setBody("source", isComposing: false)
        XCTAssertFalse(session.bodyWasEdited)
    }

    func testOlderCommitReceiptAdvancesBaselineWithoutMarkingNewerTextSaved() {
        let identity = StoreIdentity(storeID: UUID(), generation: UUID())
        let itemID = ItemID()
        let session = MemoEditorSession(
            itemID: itemID, ref: nil, isReadOnly: false, title: "", body: "", note: "",
            kind: .plainText, storeIdentity: identity
        )
        session.setBody("first", isComposing: false)
        session.setBody("newest", isComposing: false)
        let firstRef = ContentRef(
            itemID: itemID, facet: .memo, version: ContentVersion(), digest: Data(repeating: 1, count: 32)
        )

        session.markSaved(
            MemoCommitReceipt(ref: firstRef, memoFingerprint: Data(repeating: 2, count: 32)),
            revision: 1
        )

        XCTAssertEqual(session.ref, firstRef)
        XCTAssertEqual(session.body, "newest")
        XCTAssertEqual(session.status, .saving)
    }

    func testLateOlderReceiptCannotRegressNewerCommittedBaseline() {
        let identity = StoreIdentity(storeID: UUID(), generation: UUID())
        let itemID = ItemID()
        let session = MemoEditorSession(
            itemID: itemID, ref: nil, isReadOnly: false, title: "", body: "", note: "",
            kind: .plainText, storeIdentity: identity
        )
        session.setBody("first", isComposing: false)
        session.setBody("second", isComposing: false)
        let olderRef = ContentRef(
            itemID: itemID, facet: .memo, version: ContentVersion(), digest: Data(repeating: 1, count: 32)
        )
        let newerRef = ContentRef(
            itemID: itemID, facet: .memo, version: ContentVersion(), digest: Data(repeating: 3, count: 32)
        )

        session.markSaved(
            MemoCommitReceipt(ref: newerRef, memoFingerprint: Data(repeating: 4, count: 32)),
            revision: 2
        )
        session.markSaved(
            MemoCommitReceipt(ref: olderRef, memoFingerprint: Data(repeating: 2, count: 32)),
            revision: 1
        )

        XCTAssertEqual(session.ref, newerRef)
        XCTAssertEqual(session.status, .saved)
    }

    func testSelectingHistoryIsReadOnlyAndDoesNotCreateMemo() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("source", into: harness)
        let workspace = try await makeWorkspace(harness)

        await workspace.reload()
        await workspace.select(item.id)

        XCTAssertEqual(workspace.editor?.ref?.facet, .history)
        XCTAssertEqual(workspace.editor?.isReadOnly, true)
        let state = try await ContentRepository(controller: harness.controller).recordState(.item(item.id))
        guard case .item(let stored) = state.value else { return XCTFail("Missing item") }
        XCTAssertNil(stored.memoID)
    }

    func testSavingSelectedHistoryCreatesOneEditableMemoAndIsIdempotent() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("keep this", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)

        let first = try await workspace.saveSelectedHistory()
        let second = try await workspace.saveSelectedHistory()

        guard case .created(let created) = first else { return XCTFail("First save did not create") }
        guard case .existing(let existing) = second else { return XCTFail("Second save was not idempotent") }
        XCTAssertEqual(created, existing)
        XCTAssertEqual(workspace.editor?.ref, existing)
        XCTAssertEqual(workspace.editor?.isReadOnly, false)
    }

    func testExplicitMarkdownHistoryAndSavedMemoRemainExactEditableMarkdown() async throws {
        for type in ["net.daringfireball.markdown", "text/markdown"] {
            let harness = try SearchHarness.make(in: self)
            let source = "## \(type)\n\n- [ ] keep exact\n"
            let capture = try ContentStoreFixtures.capture([[(type, Data(source.utf8))]])
            let item = ContentStoreFixtures.item(capture)
            try await ContentStoreFixtures.insert(item, capture, into: harness.controller)
            let workspace = try await makeWorkspace(harness)

            await workspace.reload()
            await workspace.select(item.id)
            XCTAssertEqual(workspace.editor?.ref?.facet, .history, type)
            XCTAssertEqual(workspace.editor?.kind, .markdown, type)
            XCTAssertEqual(workspace.editor?.body, source, type)
            XCTAssertEqual(workspace.editor?.isReadOnly, true, type)

            _ = try await workspace.saveSelectedHistory()
            XCTAssertEqual(workspace.editor?.ref?.facet, .memo, type)
            XCTAssertEqual(workspace.editor?.kind, .markdown, type)
            XCTAssertEqual(workspace.editor?.body, source, type)
            XCTAssertEqual(workspace.editor?.isReadOnly, false, type)
        }
    }

    func testMovingDirtyMemoToRecentlyDeletedFlushesExactItemAndEndsEditorSession() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = LibraryService(controller: harness.controller)
        let original = try await service.create(MemoDraft(title: "Command", body: "before"))
        let workspace = try await makeWorkspace(harness)
        await workspace.open(original)
        let detachedEditor = try XCTUnwrap(workspace.editor)
        detachedEditor.setBody("after flush", isComposing: false)
        var removedRef: ContentRef?

        let removed = await workspace.moveToRecentlyDeleted(original) { ref in
            removedRef = ref
            return true
        }

        let exactRef = try XCTUnwrap(removedRef)
        XCTAssertTrue(removed)
        XCTAssertEqual(exactRef.itemID, original.itemID)
        XCTAssertEqual(exactRef.facet, .memo)
        XCTAssertNotEqual(exactRef.version, original.version)
        XCTAssertNil(workspace.editor)
        let savedAfterFlush = try await service.editingSnapshot(exactRef)
        XCTAssertEqual(savedAfterFlush.body, "after flush")

        // A detached native editor callback queued after deletion cannot recreate a draft or commit another body.
        detachedEditor.setBody("late detached change", isComposing: false)
        try await Task.sleep(for: .milliseconds(1_100))
        let savedAfterDetachedEdit = try await service.editingSnapshot(exactRef)
        XCTAssertEqual(savedAfterDetachedEdit.body, "after flush")
    }

    func testMovingComposingMemoToRecentlyDeletedIsRefusedWithoutCallingBackend() async throws {
        let harness = try SearchHarness.make(in: self)
        let ref = try await LibraryService(controller: harness.controller).create(
            MemoDraft(title: "IME", body: "start")
        )
        let workspace = try await makeWorkspace(harness)
        await workspace.open(ref)
        workspace.editor?.setBody("ni", isComposing: true)
        var backendCalled = false

        let removed = await workspace.moveToRecentlyDeleted(ref) { _ in
            backendCalled = true
            return true
        }

        XCTAssertFalse(removed)
        XCTAssertFalse(backendCalled)
        XCTAssertEqual(workspace.editor?.ref, ref)
        XCTAssertTrue(workspace.editor?.isComposing == true)
        XCTAssertNotNil(workspace.message)
    }

    func testFailedEditorFlushRefusesSoftDeleteAndKeepsEditorVisible() async throws {
        let harness = try SearchHarness.make(in: self)
        let ref = try await LibraryService(controller: harness.controller).create(
            MemoDraft(title: "Unsaved", body: "before")
        )
        let workspace = try await makeWorkspace(harness)
        await workspace.open(ref)
        try await harness.controller.close()
        workspace.editor?.setBody("must survive failed flush", isComposing: false)
        var backendCalled = false

        let removed = await workspace.moveToRecentlyDeleted(ref) { _ in
            backendCalled = true
            return true
        }

        XCTAssertFalse(removed)
        XCTAssertFalse(backendCalled)
        XCTAssertEqual(workspace.editor?.body, "must survive failed flush")
        XCTAssertEqual(workspace.editor?.status, .failed)
        XCTAssertNotNil(workspace.message)
    }

    func testConflictCopyRefusesToDeleteTheOriginalMemoIdentity() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = LibraryService(controller: harness.controller)
        let original = try await service.create(MemoDraft(title: "Shared", body: "base"))
        let workspace = try await makeWorkspace(harness)
        await workspace.open(original)
        let externalBase = try await service.editingSnapshot(original)
        workspace.editor?.setBody("local edit", isComposing: false)
        _ = try await service.commit(MemoEdit(
            title: "External", body: "external edit",
            expectedMemoFingerprint: externalBase.memoFingerprint
        ), base: original)
        var backendCalled = false

        let removed = await workspace.moveToRecentlyDeleted(original) { _ in
            backendCalled = true
            return true
        }

        XCTAssertFalse(removed)
        XCTAssertFalse(backendCalled)
        XCTAssertNotEqual(workspace.editor?.ref?.itemID, original.itemID)
        XCTAssertNotNil(workspace.message)
    }

    func testRecentlyDeletedKeepsTheSearchAndLoadsNoActiveEntries() async throws {
        let harness = try SearchHarness.make(in: self)
        _ = try await insertHistory("still active", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        workspace.updateQuery("active")

        await workspace.setScope(.recentlyDeleted)

        // The search field is never rewritten while nobody types in it, so a composition in it survives.
        XCTAssertEqual(workspace.scope, .recentlyDeleted)
        XCTAssertEqual(workspace.query, "active")
        XCTAssertTrue(workspace.entries.isEmpty)
        XCTAssertFalse(workspace.hasMoreEntries)

        // Recently Deleted is searched too, by title, from the deleted items rather than the index.
        await workspace.setQuery("still")
        XCTAssertEqual(workspace.query, "still")
        XCTAssertTrue(workspace.entries.isEmpty)
    }

    func testRecentlyDeletedSearchMatchesTitles() {
        let now = Date(timeIntervalSince1970: 1_000)
        func row(_ title: String) -> TrashFacetSnapshot {
            TrashFacetSnapshot(identity: .memo(itemID: ItemID(), memoID: UUID()), title: title, deletedAt: now,
                               purgeAfter: now.addingTimeInterval(60), canRestore: true)
        }
        let rows = [row("Deploy script"), row("部署命令"), row("Grocery list")]

        XCTAssertEqual(RecentlyDeletedPresentation.rows(rows, matching: "").map(\.title), rows.map(\.title))
        XCTAssertEqual(RecentlyDeletedPresentation.rows(rows, matching: " deploy ").map(\.title), ["Deploy script"])
        XCTAssertEqual(RecentlyDeletedPresentation.rows(rows, matching: "部署").map(\.title), ["部署命令"])
        XCTAssertEqual(RecentlyDeletedPresentation.rows(rows, matching: "nothing").map(\.title), [])
    }

    func testAllContentSearchFindsClipsAndSnippetsFromAnyList() async throws {
        let harness = try SearchHarness.make(in: self)
        let (clip, _) = try await insertHistory("deploy from a clip", into: harness)
        let snippet = try await LibraryService(controller: harness.controller)
            .create(MemoDraft(title: "Deploy snippet", body: "deploy from a snippet"))
        let workspace = try await makeWorkspace(harness)
        await workspace.setScope(.favorites)

        // All Content, the default, searches every clip and snippet, whatever list is shown.
        XCTAssertEqual(workspace.searchScope, .allContent)
        await workspace.setQuery("deploy")
        XCTAssertEqual(Set(workspace.entries.map(\.ref.itemID)), [clip.id, snippet.itemID])

        // This View searches the list shown: no favorites here.
        await workspace.setSearchScope(.thisView)
        XCTAssertEqual(workspace.entries.map(\.ref.itemID), [])

        // Without a query, the list is the list.
        await workspace.setSearchScope(.allContent)
        await workspace.setQuery("")
        XCTAssertEqual(workspace.entries.map(\.ref.itemID), [])
    }

    func testAllContentSearchShowsAnItemOnceAndPrefersItsSnippet() async throws {
        let harness = try SearchHarness.make(in: self)
        let edited = try await insertOwnedMemo("shared words", copiedAt: Date(timeIntervalSince1970: 1_000),
                                               into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()

        await workspace.setQuery("shared")

        // The clip and its edited snippet both match; one row stands for the item, and it is the snippet.
        XCTAssertEqual(workspace.entries.map(\.ref), [edited.memo])
    }

    func testOneRowPerItemKeepsTheFirstPlaceAndPrefersTheSnippet() {
        let clipOnly = ItemID()
        let both = ItemID()
        func entry(_ itemID: ItemID, _ facet: ContentFacet) -> LibraryEntry {
            let ref = ContentRef(itemID: itemID, facet: facet, version: ContentVersion(),
                                 digest: Data(repeating: facet == .memo ? 1 : 2, count: 32))
            return LibraryEntry(id: itemID, ref: ref, title: "", snippet: nil, lastCopiedAt: Date(), kind: .text,
                                isMemo: facet == .memo)
        }
        let firstPage = [entry(both, .history), entry(clipOnly, .history)]
        let secondPage = [entry(both, .memo)]

        let merged = LibraryEntry.oneRowPerItem(firstPage + secondPage)

        XCTAssertEqual(merged.map(\.id), [both, clipOnly])
        XCTAssertEqual(merged.map(\.ref.facet), [.memo, .history])
    }

    func testUndoNewSaveRestoresHistoryWithoutDeletingChangedMemo() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("undo source", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)
        _ = try await workspace.saveSelectedHistory()

        let undone = try await workspace.undoNewSave()
        XCTAssertTrue(undone)
        XCTAssertEqual(workspace.editor?.ref?.facet, .history)
        let undoneState = try await ContentRepository(controller: harness.controller).recordState(.item(item.id))
        guard case .item(let undoneItem) = undoneState.value else { return XCTFail("Missing item") }
        XCTAssertNil(undoneItem.memoID)

        _ = try await workspace.saveSelectedHistory()
        workspace.editor?.setTitle("changed after save")
        do {
            _ = try await workspace.undoNewSave()
            XCTFail("Changed memo must not be removed by undo")
        } catch {
            XCTAssertNotNil(workspace.message)
        }
        let changedState = try await ContentRepository(controller: harness.controller).recordState(.item(item.id))
        guard case .item(let changedItem) = changedState.value else { return XCTFail("Missing changed item") }
        XCTAssertNotNil(changedItem.memoID)
    }

    func testBlankNewEditorDoesNotCreateARecord() async throws {
        let harness = try SearchHarness.make(in: self)
        let workspace = try await makeWorkspace(harness)

        await workspace.startNew()
        workspace.editor?.setBody("temporary", isComposing: false)
        workspace.editor?.setBody("", isComposing: false)
        let result = try await workspace.flush()
        let recent = try await ContentRepository(controller: harness.controller).recent(limit: 10)

        XCTAssertNil(result)
        XCTAssertTrue(recent.isEmpty)
    }

    func testExistingMemoEditCommitsAndReopens() async throws {
        let harness = try SearchHarness.make(in: self)
        let ref = try await LibraryService(controller: harness.controller).create(
            MemoDraft(title: "Command", body: "git status", kind: .code)
        )
        let workspace = try await makeWorkspace(harness)
        await workspace.open(ref)
        workspace.editor?.setBody("git status --short", isComposing: false)

        let updatedValue = try await workspace.flush()
        let updated = try XCTUnwrap(updatedValue)
        let snapshot = try await LibraryService(controller: harness.controller).editingSnapshot(updated)

        XCTAssertEqual(updated.itemID, ref.itemID)
        XCTAssertEqual(snapshot.body, "git status --short")
        XCTAssertEqual(workspace.editor?.status, .saved)
    }

    func testConcurrentMemoEditsPreserveWinnerAndCreateConflictCopy() async throws {
        let harness = try SearchHarness.make(in: self)
        let original = try await LibraryService(controller: harness.controller).create(
            MemoDraft(title: "Prompt", body: "original")
        )
        let first = try await makeWorkspace(harness)
        let second = try await makeWorkspace(harness)
        await first.open(original)
        await second.open(original)
        first.editor?.setBody("first", isComposing: false)
        second.editor?.setBody("second", isComposing: false)

        let winnerValue = try await first.flush()
        let conflictValue = try await second.flush()
        let winner = try XCTUnwrap(winnerValue)
        let conflict = try XCTUnwrap(conflictValue)
        let winnerSnapshot = try await LibraryService(controller: harness.controller).editingSnapshot(winner)
        let conflictSnapshot = try await LibraryService(controller: harness.controller).editingSnapshot(conflict)

        XCTAssertEqual(winner.itemID, original.itemID)
        XCTAssertNotEqual(conflict.itemID, original.itemID)
        XCTAssertEqual(winnerSnapshot.body, "first")
        XCTAssertEqual(conflictSnapshot.body, "second")
    }

    func testNewMemoCommitsThroughCoordinatorAndSurvivesReopen() async throws {
        let harness = try SearchHarness.make(in: self)
        let workspace = try await makeWorkspace(harness)
        await workspace.startNew()
        workspace.editor?.setTitle("Prompt")
        workspace.editor?.setBody("Explain concurrency", isComposing: false)
        workspace.editor?.setKind(.prompt)

        let committed = try await workspace.flush()
        let ref = try XCTUnwrap(committed)
        let reopened = try await LibraryService(controller: harness.controller).editingSnapshot(ref)

        XCTAssertEqual(reopened.title, "Prompt")
        XCTAssertEqual(reopened.body, "Explain concurrency")
        XCTAssertEqual(reopened.kind, .prompt)
        XCTAssertEqual(workspace.editor?.status, .saved)
    }

    func testMarkedTextPersistsAsDraftButDoesNotCommitUntilCompositionEnds() async throws {
        let harness = try SearchHarness.make(in: self)
        let workspace = try await makeWorkspace(harness)
        await workspace.startNew()
        workspace.editor?.setBody("ni", isComposing: true)

        let composingResult = try await workspace.flush()
        let beforeCommit = try await ContentRepository(controller: harness.controller).recent(limit: 10)
        XCTAssertNil(composingResult)
        XCTAssertTrue(beforeCommit.isEmpty)

        workspace.editor?.setBody("你", isComposing: false)
        let committed = try await workspace.flush()
        let ref = try XCTUnwrap(committed)
        let snapshot = try await LibraryService(controller: harness.controller).editingSnapshot(ref)
        XCTAssertEqual(snapshot.body, "你")
    }

    func testRecoveredDraftIsOfferedAndCommitsWithoutChangingItsIdentity() async throws {
        let harness = try SearchHarness.make(in: self)
        let identity = try await harness.controller.identity()
        let draftDirectory = harness.directory.appendingPathComponent("Drafts")
        let store = try DraftStore(directory: draftDirectory, identity: identity)
        let draft = RecoverableDraft(
            draftID: UUID(), sessionID: UUID(), itemID: ItemID(), conflictItemID: ItemID(),
            storeIdentity: identity, base: nil, baseMemoFingerprint: nil, title: "Recovered",
            body: "restore me", kind: .plainText, languageHint: nil, note: "",
            isComposing: false, revision: 1, savedAt: Date()
        )
        try await store.write(draft)
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller, draftDirectory: draftDirectory,
            searchService: harness.service
        )

        XCTAssertEqual(workspace.recoveredDrafts.map(\.id), [draft.draftID])
        await workspace.recoverDraft(draft.draftID)
        let committed = try await workspace.flush()
        let ref = try XCTUnwrap(committed)

        XCTAssertEqual(ref.itemID, draft.itemID)
        let snapshot = try await LibraryService(controller: harness.controller).editingSnapshot(ref)
        XCTAssertEqual(snapshot.body, "restore me")
    }

    func testRecoveredCompositionIsNormalizedAndCanBeEditedAfterRestart() async throws {
        let harness = try SearchHarness.make(in: self)
        let identity = try await harness.controller.identity()
        let draftDirectory = harness.directory.appendingPathComponent("Drafts")
        let store = try DraftStore(directory: draftDirectory, identity: identity)
        let draft = RecoverableDraft(
            draftID: UUID(), sessionID: UUID(), itemID: ItemID(), conflictItemID: ItemID(),
            storeIdentity: identity, base: nil, baseMemoFingerprint: nil, title: "Composing",
            body: "ni", kind: .plainText, languageHint: nil, note: "",
            isComposing: true, revision: 1, savedAt: Date()
        )
        try await store.write(draft)
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller, draftDirectory: draftDirectory,
            searchService: harness.service
        )

        await workspace.recoverDraft(draft.draftID)
        XCTAssertEqual(workspace.editor?.isComposing, false)
        workspace.editor?.setBody("你", isComposing: false)
        let committedValue = try await workspace.flush()
        let committed = try XCTUnwrap(committedValue)
        let snapshot = try await LibraryService(controller: harness.controller).editingSnapshot(committed)
        XCTAssertEqual(snapshot.body, "你")
    }

    func testLegacyDraftWithChangedBaselineRequiresReviewAndSavesStableRecoveredCopy() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = LibraryService(controller: harness.controller)
        let identity = try await harness.controller.identity()
        let base = try await service.create(MemoDraft(title: "Winner", body: "original"))
        let baseline = try await service.editingSnapshot(base)
        let conflictItemID = ItemID()
        let draftDirectory = harness.directory.appendingPathComponent("Drafts")
        let store = try DraftStore(directory: draftDirectory, identity: identity)
        let draft = RecoverableDraft(
            draftID: UUID(), sessionID: UUID(), itemID: base.itemID, conflictItemID: conflictItemID,
            storeIdentity: identity, base: base, baseMemoFingerprint: baseline.memoFingerprint,
            title: "Recovered title", body: "recovered body", kind: .plainText,
            languageHint: nil, note: "recovered note", isComposing: false, revision: 1, savedAt: Date(),
            bodyWasEdited: nil
        )
        try await store.write(draft)
        _ = try await service.commit(MemoEdit(
            title: "Changed winner", body: "changed body", expectedMemoFingerprint: baseline.memoFingerprint
        ), base: base)
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller, draftDirectory: draftDirectory, searchService: harness.service
        )

        XCTAssertEqual(workspace.recoveredDrafts.first?.requiresReview, true)
        await workspace.recoverDraft(draft.draftID)
        XCTAssertEqual(workspace.recoveryReviewDraftID, draft.draftID)
        XCTAssertEqual(workspace.editor?.title, "Recovered title")
        XCTAssertEqual(workspace.editor?.body, "recovered body")
        XCTAssertEqual(workspace.editor?.isReadOnly, true)
        let keptBeforeSave = try await store.load(draft.draftID)
        XCTAssertNotNil(keptBeforeSave)

        let savedRecoveredCopy = await workspace.saveRecoveredCopy()
        let recovered = try XCTUnwrap(savedRecoveredCopy)
        XCTAssertEqual(recovered.itemID, conflictItemID)
        let recoveredSnapshot = try await service.editingSnapshot(recovered)
        XCTAssertEqual(recoveredSnapshot.title, "Recovered title")
        XCTAssertEqual(recoveredSnapshot.body, "recovered body")
        let winner = try await ContentRepository(controller: harness.controller).summaries(for: [base.itemID])
        let winnerRef = try XCTUnwrap(winner.first?.memo)
        let winnerSnapshot = try await service.editingSnapshot(winnerRef)
        XCTAssertEqual(winnerSnapshot.ref, winnerRef)
        XCTAssertEqual(winnerSnapshot.title, "Changed winner")
        let removedAfterSave = try await store.load(draft.draftID)
        XCTAssertNil(removedAfterSave)
        XCTAssertTrue(workspace.recoveredDrafts.isEmpty)
    }

    func testRecoveredDraftRestoresExplicitBodyEditIntent() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = LibraryService(controller: harness.controller)
        let identity = try await harness.controller.identity()
        let base = try await service.create(MemoDraft(title: "Base", body: "original"))
        let snapshot = try await service.editingSnapshot(base)
        let draftDirectory = harness.directory.appendingPathComponent("Drafts")
        let store = try DraftStore(directory: draftDirectory, identity: identity)
        let draft = RecoverableDraft(
            draftID: UUID(), sessionID: UUID(), itemID: base.itemID, conflictItemID: ItemID(),
            storeIdentity: identity, base: base, baseMemoFingerprint: snapshot.memoFingerprint,
            title: "Recovered", body: "changed body", kind: .plainText,
            languageHint: nil, note: "", isComposing: false, revision: 1, savedAt: Date(),
            bodyWasEdited: true
        )
        try await store.write(draft)
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller, draftDirectory: draftDirectory, searchService: harness.service
        )

        await workspace.recoverDraft(draft.draftID)
        XCTAssertEqual(workspace.editor?.bodyWasEdited, true)
        let flushed = try await workspace.flush()
        let recoveredRef = try XCTUnwrap(flushed)
        let recovered = try await service.editingSnapshot(recoveredRef)
        XCTAssertEqual(recovered.body, "changed body")
        XCTAssertNotEqual(recovered.ref.version, snapshot.ref.version)
    }

    func testRecoveredDraftRetainsInheritedBodyModeForConversionConfirmation() async throws {
        let harness = try SearchHarness.make(in: self)
        let identity = try await harness.controller.identity()
        let capture = try ContentStoreFixtures.capture([[
            ("public.rtf", Data("{\\rtf1\\ansi inherited}".utf8)),
        ]])
        let item = ContentStoreFixtures.item(capture)
        try await ContentStoreFixtures.insert(item, capture, into: harness.controller)
        let service = LibraryService(controller: harness.controller)
        let base = try await service.saveAsMemo(item.id).ref
        let snapshot = try await service.editingSnapshot(base)
        let draftDirectory = harness.directory.appendingPathComponent("Drafts")
        let store = try DraftStore(directory: draftDirectory, identity: identity)
        let draft = RecoverableDraft(
            draftID: UUID(), sessionID: UUID(), itemID: base.itemID, conflictItemID: ItemID(),
            storeIdentity: identity, base: base, baseMemoFingerprint: snapshot.memoFingerprint,
            title: snapshot.title, body: snapshot.body, kind: snapshot.kind,
            languageHint: nil, note: "draft", isComposing: false, revision: 1, savedAt: Date(),
            bodyWasEdited: false
        )
        try await store.write(draft)
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller, draftDirectory: draftDirectory, searchService: harness.service
        )

        await workspace.recoverDraft(draft.draftID)

        XCTAssertEqual(workspace.editor?.bodyMode, .inheritedCapture)
    }

    func testCorruptDraftDoesNotHideHealthyRecoveryOrBlockWorkspaceStartup() async throws {
        let harness = try SearchHarness.make(in: self)
        let identity = try await harness.controller.identity()
        let draftDirectory = harness.directory.appendingPathComponent("Drafts")
        let store = try DraftStore(directory: draftDirectory, identity: identity)
        let healthy = RecoverableDraft(
            draftID: UUID(), sessionID: UUID(), itemID: ItemID(), conflictItemID: ItemID(),
            storeIdentity: identity, base: nil, baseMemoFingerprint: nil, title: "Healthy",
            body: "recover me", kind: .plainText, languageHint: nil, note: "",
            isComposing: false, revision: 1, savedAt: Date()
        )
        try await store.write(healthy)
        let corruptID = UUID()
        let corruptURL = draftDirectory.appendingPathComponent("\(corruptID.uuidString).json")
        try Data("not-json".utf8).write(to: corruptURL, options: .atomic)

        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller, draftDirectory: draftDirectory,
            searchService: harness.service
        )

        XCTAssertEqual(workspace.recoveredDrafts.map(\.id), [healthy.draftID])
        XCTAssertNotNil(workspace.recoveryNotice)
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptURL.path))

        await workspace.reload()
        XCTAssertNotNil(workspace.recoveryNotice)
    }

    func testComposingClosePersistsDraftAndWorkspaceCanResume() async throws {
        let harness = try SearchHarness.make(in: self)
        let workspace = try await makeWorkspace(harness)
        await workspace.startNew()
        workspace.editor?.setBody("ni", isComposing: true)

        let canClose = await workspace.prepareToClose()
        XCTAssertTrue(canClose)
        XCTAssertTrue(workspace.isClosing)

        workspace.resumeAfterCloseCancellation()
        XCTAssertFalse(workspace.isClosing)
        workspace.editor?.setBody("你", isComposing: false)
        let committed = try await workspace.flush()
        XCTAssertNotNil(committed)
    }

    func testClosingWhileCopyReadIsInFlightPreventsPasteboardWrite() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("must not copy after close", into: harness)
        let repository = ContentRepository(controller: harness.controller)
        let gate = BlockingClipboardRead()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("keeptide.close-test.\(UUID().uuidString)"))
        pasteboard.clearContents()
        let pasteService = PasteService(
            pasteboard: pasteboard,
            read: { ref in
                await gate.block()
                return try await repository.read(ref)
            },
            recordUse: { _ in },
            didWrite: { _ in }
        )
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller,
            draftDirectory: harness.directory.appendingPathComponent("Drafts"),
            searchService: harness.service,
            pasteService: pasteService,
            refreshSearch: { try await harness.consumer.synchronize() }
        )
        await workspace.reload()
        await workspace.select(item.id)

        let copy = Task { await workspace.copyCurrent() }
        await gate.waitUntilBlocked()
        let canClose = await workspace.prepareToClose()
        await gate.release()
        let outcome = await copy.value

        XCTAssertTrue(canClose)
        XCTAssertEqual(outcome, .refused(.stale))
        XCTAssertTrue(pasteboard.pasteboardItems?.isEmpty ?? true)
    }

    func testMemoQueryUsesSearchResultsAndDropsAStaleSelection() async throws {
        let harness = try SearchHarness.make(in: self)
        _ = try await LibraryService(controller: harness.controller).create(
            MemoDraft(title: "First", body: "alpha")
        )
        let wanted = try await LibraryService(controller: harness.controller).create(
            MemoDraft(title: "Second", body: "并发提示")
        )
        let workspace = try await makeWorkspace(harness)

        await workspace.setScope(.allSnippets)
        await workspace.setQuery("并发")

        XCTAssertEqual(workspace.entries.map(\.ref), [wanted])
        XCTAssertNil(workspace.selectedEntryID)
    }

    func testMemoSearchPaginatesWithoutDuplicatingRows() async throws {
        let harness = try SearchHarness.make(in: self)
        for index in 0..<105 {
            _ = try await LibraryService(controller: harness.controller).create(
                MemoDraft(title: "Memo \(index)", body: "body \(index)")
            )
        }
        try await harness.consumer.synchronize()
        let workspace = try await makeWorkspace(harness)

        await workspace.setScope(.allSnippets)
        XCTAssertEqual(workspace.entries.count, 100)
        XCTAssertTrue(workspace.hasMoreEntries)

        await workspace.loadMore()
        XCTAssertEqual(workspace.entries.count, 105)
        XCTAssertEqual(Set(workspace.entries.map(\.ref)).count, 105)
        XCTAssertFalse(workspace.hasMoreEntries)
    }

    func testTypingQueriesDoesNotForceIndexSynchronizationButExplicitReloadDoes() async throws {
        let harness = try SearchHarness.make(in: self)
        let counter = SearchRefreshCounter()
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller,
            draftDirectory: harness.directory.appendingPathComponent("Drafts"),
            searchService: harness.service,
            refreshSearch: { await counter.increment() }
        )

        await workspace.setQuery("a")
        await workspace.setQuery("ab")
        let afterTyping = await counter.value
        XCTAssertEqual(afterTyping, 0)

        await workspace.reload()
        let afterReload = await counter.value
        XCTAssertEqual(afterReload, 1)
    }

    func testShowInLibraryGoesToTheListTheItemIsInAndSelectsIt() async throws {
        let harness = try SearchHarness.make(in: self)
        let prompts = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let library = LibraryService(controller: harness.controller)
        let filed = try await library.create(MemoDraft(title: "Filed", body: "in Prompts",
                                                       collectionIDs: [prompts.value.id]))
        let loose = try await library.create(MemoDraft(title: "Loose", body: "in no collection"))
        let (clipItem, clipCapture) = try await insertHistory("a clip", into: harness)
        let clip = ContentStoreFixtures.ref(clipItem, clipCapture)
        try await harness.consumer.synchronize()
        let workspace = try await makeWorkspace(harness)

        // A snippet's list is its collection, or All Snippets; a clip's is Recent Clips. The list comes first, then
        // the row, which the window selects from what the workspace reveals.
        await workspace.open(LibraryOpenRequest(ref: filed, generation: 1))
        XCTAssertEqual(workspace.scope, .collection(prompts.value.id))
        XCTAssertEqual(workspace.editor?.ref, filed)
        XCTAssertEqual(workspace.revealed,
                       LibraryReveal(scope: .collection(prompts.value.id), ref: filed, generation: 1))
        await workspace.open(LibraryOpenRequest(ref: loose, generation: 2))
        XCTAssertEqual(workspace.scope, .allSnippets)
        XCTAssertEqual(workspace.revealed?.itemID, loose.itemID)
        await workspace.open(LibraryOpenRequest(ref: clip, generation: 3))
        XCTAssertEqual(workspace.scope, .recentClips)
        XCTAssertEqual(workspace.revealed, LibraryReveal(scope: .recentClips, ref: clip, generation: 3))

        // A clip saved as a snippet shows as the snippet when the request asks, and as the clip when it does not.
        let saved = try await library.saveAsMemo(clip.itemID, collectionIDs: [prompts.value.id]).ref
        try await harness.consumer.synchronize()
        await workspace.open(LibraryOpenRequest(ref: clip, showsSnippet: true, generation: 4))
        XCTAssertEqual(workspace.scope, .collection(prompts.value.id))
        XCTAssertEqual(workspace.editor?.ref, saved)
        await workspace.open(LibraryOpenRequest(ref: clip, generation: 5))
        XCTAssertEqual(workspace.scope, .recentClips)
        XCTAssertEqual(workspace.editor?.ref, clip)
        XCTAssertNil(workspace.message)
    }

    func testShowInLibraryOnTheListShownReadsItAgainAndClearsTheSearch() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        _ = try await library.create(MemoDraft(title: "Earlier", body: "already listed"))
        try await harness.consumer.synchronize()
        let workspace = try await makeWorkspace(harness)
        await workspace.setScope(.allSnippets)
        workspace.updateQuery("earlier")
        await workspace.setScope(.allSnippets)
        // Saved from quick access while the library shows All Snippets, with a search that would hide it.
        let saved = try await library.create(MemoDraft(title: "Saved just now", body: "from quick access"))
        await workspace.open(LibraryOpenRequest(ref: saved, generation: 1))
        XCTAssertEqual(workspace.scope, .allSnippets)
        XCTAssertEqual(workspace.query, "")
        XCTAssertEqual(workspace.editor?.ref, saved)
        XCTAssertEqual(workspace.revealed, LibraryReveal(scope: .allSnippets, ref: saved, generation: 1))
        XCTAssertNil(workspace.message)
    }

    func testRenamingTheVisibleSelectionKeepsItsSearchFilterAndList() async throws {
        let harness = try SearchHarness.make(in: self)
        let prompts = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let library = LibraryService(controller: harness.controller)
        let visible = try await library.create(MemoDraft(
            title: "Weekly opening", body: "visible search result", collectionIDs: [prompts.value.id]
        ))
        _ = try await library.create(MemoDraft(
            title: "Weekly ending", body: "excluded by the filter", kind: .promptTemplate,
            collectionIDs: [prompts.value.id]
        ))
        try await harness.consumer.synchronize()
        let workspace = try await makeWorkspace(harness)
        await workspace.refreshCollections()
        await workspace.setScope(.collection(prompts.value.id))
        await workspace.setSearchScope(.thisView)
        _ = await workspace.setFavorite([visible], isFavorite: true)
        workspace.setFilter(LibraryFilter(favoritesOnly: true))
        try await SearchTestSupport.waitUntil {
            !workspace.isLoading && workspace.entries.map(\.ref) == [visible]
        }
        await workspace.setQuery("weekly")
        XCTAssertEqual(workspace.entries.map(\.ref), [visible])
        await workspace.select(visible.itemID)

        await workspace.open(LibraryOpenRequest(
            ref: visible, showsSnippet: true, focusTitle: true, generation: 1
        ))

        XCTAssertEqual(workspace.scope, .collection(prompts.value.id))
        XCTAssertEqual(workspace.searchScope, .thisView)
        XCTAssertEqual(workspace.query, "weekly")
        XCTAssertEqual(workspace.filter, LibraryFilter(favoritesOnly: true))
        XCTAssertEqual(workspace.entries.map(\.ref), [visible])
        XCTAssertEqual(workspace.selectedEntryID, visible.itemID)
        XCTAssertEqual(workspace.editor?.ref, visible)
    }

    func testANewSnippetForACollectionThatWentGoesToUnfiledAndSaysSo() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = CollectionService(controller: harness.controller)
        let prompts = try await service.create(CollectionDraft(name: "Prompts", color: "blue"))
        let workspace = try await makeWorkspace(harness)
        _ = try await service.delete(prompts)
        await workspace.startNew(in: .collection(prompts.value.id))
        XCTAssertEqual(workspace.scope, .allSnippets)
        XCTAssertNotNil(workspace.editor)
        XCTAssertEqual(workspace.editor?.collectionIDs, [])
        XCTAssertEqual(workspace.message, "This collection no longer exists.")
    }

    func testANewSnippetGoesWhereTheListPutsItAndThatListShows() async throws {
        let harness = try SearchHarness.make(in: self)
        let prompts = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let workspace = try await makeWorkspace(harness)
        let cases: [(from: LibraryScope, to: LibraryScope)] = [
            (.recentClips, .allSnippets), (.favorites, .allSnippets), (.recentlyDeleted, .allSnippets),
            (.allSnippets, .allSnippets), (.uncategorized, .uncategorized),
            (.collection(prompts.value.id), .collection(prompts.value.id)),
        ]
        for item in cases {
            await workspace.setScope(item.from)
            await workspace.startNew()
            XCTAssertEqual(workspace.scope, item.to, "\(item.from)")
            XCTAssertNotNil(workspace.editor, "\(item.from)")
            XCTAssertEqual(workspace.editor?.collectionIDs, item.to.collectionID.map { [$0] } ?? [], "\(item.from)")
            XCTAssertNil(workspace.message, "\(item.from)")
        }
        // Asked for from quick access, the list asked for decides.
        await workspace.setScope(.recentClips)
        await workspace.startNew(in: .collection(prompts.value.id))
        XCTAssertEqual(workspace.scope, .collection(prompts.value.id))
        XCTAssertEqual(workspace.editor?.collectionIDs, [prompts.value.id])
    }

    private func makeWorkspace(_ harness: SearchHarness) async throws -> LibraryWorkspace {
        try await LibraryWorkspace.make(
            controller: harness.controller,
            draftDirectory: harness.directory.appendingPathComponent("Drafts"),
            searchService: harness.service,
            refreshSearch: { try await harness.consumer.synchronize() }
        )
    }

    /// A workspace that copies to a clipboard of the test's own, holding "existing" until something is copied.
    private func makeCopyingWorkspace(_ harness: SearchHarness) async throws -> (LibraryWorkspace, NSPasteboard) {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("existing", forType: .string)
        let repository = ContentRepository(controller: harness.controller)
        let pasteService = PasteService(pasteboard: pasteboard, read: { try await repository.read($0) },
                                        recordUse: { _ in }, didWrite: { _ in })
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller,
            draftDirectory: harness.directory.appendingPathComponent("Drafts"),
            searchService: harness.service,
            pasteService: pasteService,
            refreshSearch: { try await harness.consumer.synchronize() }
        )
        return (workspace, pasteboard)
    }

    func testNativeQueryPublishesSynchronouslyAndLatestInputWins() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, capture) = try await insertHistory("abc final query", into: harness)
        _ = try await insertHistory("ab intermediate query", into: harness)
        try await harness.consumer.synchronize()
        let workspace = try await makeWorkspace(harness)

        workspace.updateQuery("a")
        XCTAssertEqual(workspace.query, "a")
        workspace.updateQuery("ab")
        XCTAssertEqual(workspace.query, "ab")
        workspace.updateQuery("abc")
        XCTAssertEqual(workspace.query, "abc")
        await workspace.setQuery("abc")
        XCTAssertEqual(workspace.query, "abc")
        XCTAssertEqual(workspace.entries.count, 1)
        XCTAssertEqual(workspace.entries.map(\.ref), [ContentStoreFixtures.ref(item, capture)])
    }

    func testReopenRestartsQueryCancelledDuringClose() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, capture) = try await insertHistory("abc target", into: harness)
        _ = try await insertHistory("other item", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        XCTAssertEqual(workspace.entries.count, 2)

        workspace.updateQuery("abc")
        let closed = await workspace.prepareToClose()
        XCTAssertTrue(closed)
        workspace.resumeAfterCloseCancellation()
        await workspace.setQuery("abc")
        XCTAssertEqual(workspace.query, "abc")
        XCTAssertEqual(workspace.entries.map(\.ref), [ContentStoreFixtures.ref(item, capture)])
    }

    func testSavingHistoryRefreshesTheRowMarker() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("mark me", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)
        XCTAssertEqual(workspace.entries.first { $0.id == item.id }?.isMemo, false)

        _ = try await workspace.saveSelectedHistory()

        XCTAssertEqual(workspace.entries.first { $0.id == item.id }?.isMemo, true)
        XCTAssertEqual(workspace.selectedEntryID, item.id)
        XCTAssertEqual(workspace.editor?.ref?.facet, .memo)
    }

    func testSnippetScopesOrderByLastUse() async throws {
        let harness = try SearchHarness.make(in: self)
        let older = try await insertOwnedMemo("older", copiedAt: Date(timeIntervalSince1970: 1_000), into: harness)
        let newer = try await insertOwnedMemo("newer", copiedAt: Date(timeIntervalSince1970: 2_000), into: harness)
        try await LocalUsageStore(controller: harness.controller).record(
            UseReceipt(ref: older.memo, occurredAt: Date(timeIntervalSince1970: 3_000), outcome: .success),
            now: Date(timeIntervalSince1970: 3_000)
        )
        let workspace = try await makeWorkspace(harness)

        await workspace.setScope(.allSnippets)
        XCTAssertEqual(workspace.entries.map(\.ref), [older.memo, newer.memo])

        await workspace.setScope(.recentClips)
        XCTAssertEqual(workspace.entries.map(\.ref), [newer.history, older.history])
    }

    func testSavingSelectedHistoryIntoACollectionAsFavorite() async throws {
        let harness = try SearchHarness.make(in: self)
        let collection = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let (item, _) = try await insertHistory("file me", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)

        let outcome = try await workspace.saveSelectedHistory(collectionID: collection.value.id, isFavorite: true)

        guard case .created = outcome else { return XCTFail("Expected a new snippet") }
        XCTAssertEqual(workspace.editor?.isReadOnly, false)
        XCTAssertTrue(workspace.canUndoNewSave)
        let saved = try await storedItem(item.id, in: harness)
        XCTAssertEqual(saved.collectionIDs, [collection.value.id])
        XCTAssertTrue(saved.isFavorite)

        let undone = try await workspace.undoNewSave()

        XCTAssertTrue(undone)
        let restored = try await storedItem(item.id, in: harness)
        XCTAssertNil(restored.memoID)
        XCTAssertEqual(restored.collectionIDs, [])
        XCTAssertFalse(restored.isFavorite)
    }

    func testBatchSaveStopsAtFirstFailureAndReportsSaved() async throws {
        let harness = try SearchHarness.make(in: self)
        let (first, firstCapture) = try await insertHistory("first", into: harness)
        let (already, alreadyCapture) = try await insertHistory("already a snippet", into: harness)
        let (trashed, trashedCapture) = try await insertHistory("its snippet is in recently deleted", into: harness)
        let (last, lastCapture) = try await insertHistory("last", into: harness)
        let library = LibraryService(controller: harness.controller)
        let alreadyRef = try await library.saveAsMemo(already.id).ref
        let trashedMemo = try await library.saveAsMemo(trashed.id).ref
        let identity = try await harness.controller.identity()
        _ = try await LifecycleService(controller: harness.controller).remove(
            ref: trashedMemo, at: Date(), expecting: identity,
            permit: StoreSafetyGate(controller: harness.controller).permit(.maintenance)
        )
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        let refs = [
            ContentStoreFixtures.ref(first, firstCapture), ContentStoreFixtures.ref(already, alreadyCapture),
            ContentStoreFixtures.ref(trashed, trashedCapture), ContentStoreFixtures.ref(last, lastCapture),
        ]

        let outcome = await workspace.saveCheckedHistory(refs)

        XCTAssertEqual(outcome.saved.map(\.itemID), [first.id])
        XCTAssertEqual(outcome.saved.map(\.facet), [.memo])
        XCTAssertEqual(outcome.alreadySaved, [alreadyRef])
        XCTAssertEqual(outcome.failure?.ref, refs[2])
        XCTAssertEqual(outcome.failure?.error as? StoreError, .staleReference)
        let savedFirst = try await storedItem(first.id, in: harness)
        XCTAssertNotNil(savedFirst.memoID)
        let untouchedLast = try await storedItem(last.id, in: harness)
        XCTAssertNil(untouchedLast.memoID)
        XCTAssertFalse(workspace.canUndoNewSave)
        XCTAssertNil(workspace.editor)
        XCTAssertEqual(workspace.entries.first { $0.id == first.id }?.isMemo, true)
    }

    func testBatchSaveRefusesAClipWhoseSnippetIsInRecentlyDeleted() async throws {
        let harness = try SearchHarness.make(in: self)
        let (fine, fineCapture) = try await insertHistory("fine", into: harness)
        let (trashed, trashedCapture) = try await insertHistory("its snippet is in recently deleted", into: harness)
        let trashedMemo = try await LibraryService(controller: harness.controller).saveAsMemo(trashed.id).ref
        let identity = try await harness.controller.identity()
        _ = try await LifecycleService(controller: harness.controller).remove(
            ref: trashedMemo, at: Date(), expecting: identity,
            permit: StoreSafetyGate(controller: harness.controller).permit(.maintenance)
        )
        let workspace = try await makeWorkspace(harness)
        let refs = [ContentStoreFixtures.ref(fine, fineCapture), ContentStoreFixtures.ref(trashed, trashedCapture)]

        let outcome = await workspace.saveHistory(refs)

        XCTAssertTrue(outcome.saved.isEmpty)
        XCTAssertEqual(outcome.failure?.ref, refs[1])
        XCTAssertEqual(outcome.failure?.error as? LibraryWorkspaceError, .snippetInRecentlyDeleted)
        let untouched = try await storedItem(fine.id, in: harness)
        XCTAssertNil(untouched.memoID)
    }

    func testSavingHistoryKeepsTheLoadedPagesAndTheSelection() async throws {
        let harness = try SearchHarness.make(in: self)
        try await harness.insertTextItems(count: 105, prefix: "clip")
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.loadMore()
        XCTAssertEqual(workspace.entries.count, 105)
        let beyondTheFirstPage = try XCTUnwrap(workspace.entries.last)
        await workspace.select(beyondTheFirstPage.id)
        XCTAssertEqual(workspace.selectedEntryID, beyondTheFirstPage.id)

        _ = try await workspace.saveSelectedHistory()

        XCTAssertEqual(workspace.entries.count, 105)
        XCTAssertEqual(workspace.selectedEntryID, beyondTheFirstPage.id)
        XCTAssertEqual(workspace.entries.last?.id, beyondTheFirstPage.id)
        XCTAssertEqual(workspace.entries.last?.isMemo, true)
        XCTAssertEqual(workspace.editor?.ref?.facet, .memo)
    }

    func testBatchSaveRefusesAnUnavailableClipBeforeSavingAnything() async throws {
        let harness = try SearchHarness.make(in: self)
        let (fine, fineCapture) = try await insertHistory("fine", into: harness)
        let capture = try ContentStoreFixtures.localReferenceCapture()
        let reference = ContentStoreFixtures.item(capture)
        try await ContentStoreFixtures.insertLocalReference(reference, capture, into: harness.controller)
        // Without its local file access the reference has to be relocated before its content can be used.
        try await FileAccessStore(controller: harness.controller).remove(
            representationID: try XCTUnwrap(capture.representations.first).id,
            permit: StoreSafetyGate(controller: harness.controller).permit(.maintenance)
        )
        let workspace = try await makeWorkspace(harness)
        let refs = [ContentStoreFixtures.ref(fine, fineCapture), ContentStoreFixtures.ref(reference, capture)]

        let outcome = await workspace.saveHistory(refs)

        XCTAssertTrue(outcome.saved.isEmpty)
        XCTAssertEqual(outcome.failure?.ref, refs[1])
        XCTAssertEqual(outcome.failure?.error as? LibraryWorkspaceError, .contentUnavailable)
        let untouched = try await storedItem(fine.id, in: harness)
        XCTAssertNil(untouched.memoID)
    }

    func testEntriesCarrySourceAppAndCollection() async throws {
        let harness = try SearchHarness.make(in: self)
        let collection = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let filed = try await insertOwnedMemo("filed", copiedAt: Date(timeIntervalSince1970: 1_000),
                                              collectionID: collection.value.id, into: harness)
        let workspace = try await makeWorkspace(harness)

        await workspace.setScope(.collection(collection.value.id))
        XCTAssertEqual(workspace.entries.map(\.ref), [filed.memo])
        XCTAssertEqual(workspace.entries.first?.collectionIDs, [collection.value.id])
        XCTAssertEqual(workspace.entries.first?.sourceApp, "test.source")

        await workspace.setScope(.recentClips)
        XCTAssertEqual(workspace.entries.map(\.ref), [filed.history])
        XCTAssertEqual(workspace.entries.first?.sourceApp, "test.source")
        XCTAssertEqual(workspace.entries.first?.collectionIDs, [])
    }

    func testDeletingTheLastCollectionLeavesUnfiled() async throws {
        let harness = try SearchHarness.make(in: self)
        let prompts = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let filed = try await LibraryService(controller: harness.controller)
            .create(MemoDraft(body: "filed", collectionIDs: [prompts.value.id]))
        let unfiled = try await LibraryService(controller: harness.controller).create(MemoDraft(body: "unfiled"))
        let workspace = try await makeWorkspace(harness)
        await workspace.refreshCollections()
        await workspace.setScope(.uncategorized)
        XCTAssertEqual(workspace.entries.map(\.ref), [unfiled])

        let deleted = await workspace.deleteCollection(prompts)

        // Unfiled hides with the last collection; its snippets are all unfiled now, so All Snippets shows them.
        XCTAssertTrue(deleted)
        XCTAssertEqual(workspace.scope, .allSnippets)
        XCTAssertEqual(Set(workspace.entries.map(\.ref.itemID)), [filed.itemID, unfiled.itemID])
    }

    func testDeletingTheCollectionShownGoesToUnfiledWhileAnotherRemains() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = CollectionService(controller: harness.controller)
        let prompts = try await service.create(CollectionDraft(name: "Prompts", color: "blue"))
        _ = try await service.create(CollectionDraft(name: "Drafts", color: "green"))
        let filed = try await LibraryService(controller: harness.controller)
            .create(MemoDraft(body: "filed", collectionIDs: [prompts.value.id]))
        let workspace = try await makeWorkspace(harness)
        await workspace.refreshCollections()
        await workspace.setScope(.collection(prompts.value.id))

        let deleted = await workspace.deleteCollection(prompts)

        XCTAssertTrue(deleted)
        XCTAssertEqual(workspace.scope, .uncategorized)
        XCTAssertEqual(workspace.entries.map(\.ref.itemID), [filed.itemID])
    }

    func testDeletingAnotherCollectionKeepsTheListShown() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = CollectionService(controller: harness.controller)
        let prompts = try await service.create(CollectionDraft(name: "Prompts", color: "blue"))
        let drafts = try await service.create(CollectionDraft(name: "Drafts", color: "green"))
        let workspace = try await makeWorkspace(harness)
        await workspace.refreshCollections()
        await workspace.setScope(.collection(drafts.value.id))

        let deleted = await workspace.deleteCollection(prompts)

        XCTAssertTrue(deleted)
        XCTAssertEqual(workspace.scope, .collection(drafts.value.id))
    }

    // MARK: The item open in the editor

    func testSelectingARelocationRequiredClipOpensReadOnlyAndSaysWhy() async throws {
        let harness = try SearchHarness.make(in: self)
        let capture = try ContentStoreFixtures.localReferenceCapture()
        let item = ContentStoreFixtures.item(capture)
        try await ContentStoreFixtures.insertLocalReference(item, capture, into: harness.controller)
        // Without its local file access the reference has to be relocated before its content can be used.
        try await FileAccessStore(controller: harness.controller).remove(
            representationID: try XCTUnwrap(capture.representations.first).id,
            permit: StoreSafetyGate(controller: harness.controller).permit(.maintenance))
        let (workspace, pasteboard) = try await makeCopyingWorkspace(harness)

        await workspace.open(ContentStoreFixtures.ref(item, capture))

        // The clip opens read-only without a body, and its details say why its content cannot be used.
        XCTAssertEqual(workspace.editor?.ref?.itemID, item.id)
        XCTAssertEqual(workspace.editor?.isReadOnly, true)
        XCTAssertNil(workspace.editor?.body)
        XCTAssertEqual(workspace.editor?.details?.integrity, .requiresRelocation)
        XCTAssertNil(workspace.message)

        // Copying it is refused and says so; the clipboard keeps what it had.
        _ = await workspace.copyCurrent()
        XCTAssertEqual(workspace.actionMessage,
                       "This clip could not be copied. Its original formats must all be available.")
        XCTAssertEqual(pasteboard.string(forType: .string), "existing")
    }

    func testTheFilterNarrowsTheListAndAnEmptyResultStaysEmpty() async throws {
        let harness = try SearchHarness.make(in: self)
        func clip(_ representations: [(String, Data)], from app: String) async throws -> ItemValue {
            let capture = try ContentStoreFixtures.capture([representations])
            var item = ContentStoreFixtures.item(capture)
            item.sourceApp = app
            try await ContentStoreFixtures.insert(item, capture, into: harness.controller)
            return item
        }
        let note = try await clip([("public.utf8-plain-text", Data("plain synthetic note".utf8))],
                                  from: "com.example.editor")
        let address = Data("https://example.com/synthetic".utf8)
        let link = try await clip([("public.url", address), ("public.utf8-plain-text", address)],
                                  from: "com.example.browser")
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        XCTAssertEqual(Set(workspace.entries.map(\.id)), [note.id, link.id])

        workspace.setFilter(LibraryFilter(kinds: [.url]))
        try await SearchTestSupport.waitUntil { !workspace.isLoading && workspace.entries.map(\.id) == [link.id] }
        workspace.setFilter(LibraryFilter(sourceApp: "com.example.editor"))
        try await SearchTestSupport.waitUntil { !workspace.isLoading && workspace.entries.map(\.id) == [note.id] }

        // A filter that leaves nothing shows nothing, not the unfiltered recent clips.
        workspace.setFilter(LibraryFilter(kinds: [.image]))
        try await SearchTestSupport.waitUntil { !workspace.isLoading && workspace.entries.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(workspace.entries.isEmpty)
    }

    func testFavoritesOnlyKeepsTheListsFavoriteSnippets() async throws {
        let harness = try SearchHarness.make(in: self)
        let library = LibraryService(controller: harness.controller)
        let kept = try await library.create(MemoDraft(title: "Kept", body: "kept synthetic body"))
        _ = try await library.create(MemoDraft(title: "Other", body: "other synthetic body"))
        let workspace = try await makeWorkspace(harness)
        await workspace.setScope(.allSnippets)
        _ = await workspace.setFavorite([kept], isFavorite: true)

        workspace.setFilter(LibraryFilter(favoritesOnly: true))

        try await SearchTestSupport.waitUntil {
            !workspace.isLoading && workspace.entries.map(\.id) == [kept.itemID]
        }
        XCTAssertTrue(LibraryFilter.offersFavoritesOnly(in: .allSnippets))
        XCTAssertFalse(LibraryFilter.offersFavoritesOnly(in: .recentClips))
        XCTAssertFalse(LibraryFilter.offersFavoritesOnly(in: .favorites))
    }

    func testCountsFollowTheLibraryOnceChangesSettle() async throws {
        let harness = try SearchHarness.make(in: self)
        _ = try await insertHistory("one synthetic clip", into: harness)
        let memo = try await LibraryService(controller: harness.controller)
            .create(MemoDraft(title: "Snippet", body: "synthetic snippet body"))
        let workspace = try await makeWorkspace(harness)

        await workspace.reload()

        try await SearchTestSupport.waitUntil { workspace.counts != nil }
        XCTAssertEqual(workspace.counts?.clips, 1)
        XCTAssertEqual(workspace.counts?.snippets, 1)
        XCTAssertEqual(workspace.counts?.unfiled, 1)
        XCTAssertEqual(workspace.counts?.favorites, 0)
        _ = await workspace.setFavorite([memo], isFavorite: true)
        try await SearchTestSupport.waitUntil { workspace.counts?.favorites == 1 }
    }

    func testAnItemThatCannotBeOpenedIsNamedUntilAnotherOpens() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, capture) = try await insertHistory("still here", into: harness)
        let workspace = try await makeWorkspace(harness)
        let gone = ContentRef(itemID: ItemID(), facet: .history, version: ContentVersion(),
                              digest: Data(repeating: 9, count: 32))

        await workspace.open(gone)
        XCTAssertEqual(workspace.unavailableItemID, gone.itemID)
        XCTAssertEqual(workspace.message, "This item is no longer available.")

        await workspace.open(ContentStoreFixtures.ref(item, capture))
        XCTAssertNil(workspace.unavailableItemID)
        XCTAssertEqual(workspace.editor?.ref?.itemID, item.id)
    }

    func testSavingSelectedClipsSaysWhatHappened() async throws {
        let harness = try SearchHarness.make(in: self)
        let (first, firstCapture) = try await insertHistory("first to keep", into: harness)
        let (second, secondCapture) = try await insertHistory("second to keep", into: harness)
        let workspace = try await makeWorkspace(harness)
        let refs = [ContentStoreFixtures.ref(first, firstCapture), ContentStoreFixtures.ref(second, secondCapture)]

        await workspace.saveAsSnippets(refs)
        XCTAssertEqual(workspace.actionMessage, "Saved to Snippets")
        let summaries = try await ContentRepository(controller: harness.controller).summaries(for: [first.id, second.id])
        XCTAssertEqual(summaries.compactMap(\.memo).count, 2)
        // Several saved together are not undone as one new save.
        XCTAssertFalse(workspace.canUndoNewSave)

        await workspace.saveAsSnippets(refs)
        XCTAssertEqual(workspace.actionMessage, "Already in Snippets")
    }

    func testCopyingARowThatIsNotOpenCopiesThatRow() async throws {
        let harness = try SearchHarness.make(in: self)
        let (open, openCapture) = try await insertHistory("the open one", into: harness)
        let (row, rowCapture) = try await insertHistory("the row clicked", into: harness)
        let (workspace, pasteboard) = try await makeCopyingWorkspace(harness)
        await workspace.open(ContentStoreFixtures.ref(open, openCapture))

        _ = await workspace.copy(ContentStoreFixtures.ref(row, rowCapture))

        XCTAssertEqual(pasteboard.string(forType: .string), "the row clicked")
        XCTAssertEqual(workspace.actionMessage, "Copied")
        XCTAssertEqual(workspace.editor?.ref?.itemID, open.id)
    }

    func testTheOpenClipKnowsItsFormatsAndItsSnippet() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, capture) = try await insertHistory("saved before", into: harness)
        let memo = try await LibraryService(controller: harness.controller).saveAsMemo(item.id).ref
        let workspace = try await makeWorkspace(harness)

        await workspace.open(ContentStoreFixtures.ref(item, capture))

        let details = try XCTUnwrap(workspace.editor?.details)
        XCTAssertEqual(details.integrity, .complete)
        XCTAssertEqual(details.formatCount, 1)
        XCTAssertEqual(details.copyCount, item.copyCount)
        XCTAssertEqual(details.savedSnippet?.ref, memo)
        XCTAssertEqual(details.savedSnippet?.isFavorite, false)
    }

    func testASnippetSaysWhereItsClipIs() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, capture) = try await insertHistory("from a clip", into: harness)
        let library = LibraryService(controller: harness.controller)
        let memo = try await library.saveAsMemo(item.id).ref
        let written = try await library.create(MemoDraft(body: "written here"))
        let workspace = try await makeWorkspace(harness)

        await workspace.open(memo)
        XCTAssertEqual(workspace.editor?.details?.originalClip, .available(ContentStoreFixtures.ref(item, capture)))

        // Once the clip is in Recently Deleted, the snippet says until when.
        let identity = try await harness.controller.identity()
        _ = try await LifecycleService(controller: harness.controller).remove(
            ref: ContentStoreFixtures.ref(item, capture), at: Date(), expecting: identity,
            permit: StoreSafetyGate(controller: harness.controller).permit(.maintenance)
        )
        await workspace.open(written)
        await workspace.open(memo)
        guard case .recentlyDeleted = workspace.editor?.details?.originalClip else {
            return XCTFail("Expected the clip in Recently Deleted, found \(String(describing: workspace.editor?.details))")
        }

        await workspace.open(written)
        XCTAssertNil(workspace.editor?.details?.originalClip, "A snippet written in Keeptide has no clip")
    }

    func testCopyingSaysWhatHappened() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, capture) = try await insertHistory("copy me", into: harness)
        let (workspace, pasteboard) = try await makeCopyingWorkspace(harness)
        await workspace.open(ContentStoreFixtures.ref(item, capture))

        let outcome = await workspace.copyCurrent()

        XCTAssertEqual(outcome, .copied)
        XCTAssertEqual(workspace.actionMessage, "Copied")
        XCTAssertEqual(pasteboard.string(forType: .string), "copy me")
    }

    func testAnyCollectionChangeEndsTheUndoOfANewSave() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("save then star", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)
        _ = try await workspace.saveSelectedHistory()
        XCTAssertTrue(workspace.canUndoNewSave)
        let memo = try XCTUnwrap(workspace.editor?.ref)

        let starred = await workspace.setFavorite([memo], isFavorite: true)

        // The item changed since the save, so undoing the save as it was is no longer offered.
        XCTAssertTrue(starred)
        XCTAssertFalse(workspace.canUndoNewSave)
    }

    func testFavoriteOnAClipSavesItFirst() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("star me", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)
        let entry = try XCTUnwrap(workspace.entries.first { $0.id == item.id })

        await workspace.setFavorite(of: [entry.ref], to: true)

        let stored = try await storedItem(item.id, in: harness)
        XCTAssertNotNil(stored.memoID)
        XCTAssertTrue(stored.isFavorite)
        XCTAssertEqual(workspace.editor?.ref?.facet, .memo)
        XCTAssertEqual(workspace.editor?.details?.isFavorite, true)
        XCTAssertEqual(workspace.actionMessage, "Saved as Snippet · Added to Favorites")
    }

    func testFavoriteOnASavedClipMarksItsSnippet() async throws {
        let harness = try SearchHarness.make(in: self)
        let (item, _) = try await insertHistory("already kept", into: harness)
        let memo = try await LibraryService(controller: harness.controller).saveAsMemo(item.id).ref
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)
        let entry = try XCTUnwrap(workspace.entries.first { $0.id == item.id })
        XCTAssertEqual(workspace.editor?.details?.savedSnippet?.ref, memo)

        await workspace.setFavorite(of: [entry.ref], to: true)

        let stored = try await storedItem(item.id, in: harness)
        XCTAssertTrue(stored.isFavorite)
        XCTAssertEqual(workspace.editor?.ref?.facet, .history, "The clip stays open")
        XCTAssertEqual(workspace.editor?.details?.savedSnippet?.isFavorite, true)
        XCTAssertEqual(workspace.actionMessage, "Already in Snippets · Added to Favorites")
    }

    func testFilingAClipSavesItIntoTheCollection() async throws {
        let harness = try SearchHarness.make(in: self)
        let prompts = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let (item, _) = try await insertHistory("file me", into: harness)
        let workspace = try await makeWorkspace(harness)
        await workspace.reload()
        await workspace.select(item.id)
        let entry = try XCTUnwrap(workspace.entries.first { $0.id == item.id })

        await workspace.add([entry.ref], to: prompts)

        let filed = try await storedItem(item.id, in: harness)
        XCTAssertEqual(filed.collectionIDs, [prompts.value.id])
        XCTAssertEqual(workspace.actionMessage, "Saved to “Prompts”")
    }

    func testTheLibrarySaysCollectionsAreUpdatingUntilTheUpdateEnds() async throws {
        let harness = try SearchHarness.make(in: self)
        let prompts = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let update = Task { for await _ in finished {} }
        let workspace = try await LibraryWorkspace.make(
            controller: harness.controller,
            draftDirectory: harness.directory.appendingPathComponent("Drafts"),
            searchService: harness.service,
            refreshSearch: { try await harness.consumer.synchronize() },
            collectionsUpdate: update
        )
        XCTAssertTrue(workspace.isUpdatingCollections)

        finish.finish()
        try await SearchTestSupport.waitUntil { !workspace.isUpdatingCollections }
        // When it ends, the collections are read again.
        try await SearchTestSupport.waitUntil { workspace.collections.map(\.value.id) == [prompts.value.id] }
    }

    func testRemovingFromACollectionKeepsTheSnippetInItsOtherCollections() async throws {
        let harness = try SearchHarness.make(in: self)
        let service = CollectionService(controller: harness.controller)
        let prompts = try await service.create(CollectionDraft(name: "Prompts", color: "blue"))
        let shell = try await service.create(CollectionDraft(name: "Shell", color: "green"))
        let memo = try await LibraryService(controller: harness.controller)
            .create(MemoDraft(body: "filed twice", collectionIDs: [prompts.value.id, shell.value.id]))
        let workspace = try await makeWorkspace(harness)
        await workspace.refreshCollections()
        await workspace.setScope(.collection(prompts.value.id))
        let entry = try XCTUnwrap(workspace.entries.first)

        await workspace.removeFromCollection([entry.ref])

        let stored = try await storedItem(memo.itemID, in: harness)
        XCTAssertEqual(stored.collectionIDs, [shell.value.id])
        XCTAssertEqual(workspace.entries, [])
    }

    func testRemovingFromACollectionLeavesTheSnippetUnfiled() async throws {
        let harness = try SearchHarness.make(in: self)
        let prompts = try await CollectionService(controller: harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let memo = try await LibraryService(controller: harness.controller)
            .create(MemoDraft(body: "filed", collectionIDs: [prompts.value.id]))
        let workspace = try await makeWorkspace(harness)
        await workspace.refreshCollections()
        await workspace.setScope(.collection(prompts.value.id))
        let entry = try XCTUnwrap(workspace.entries.first)

        await workspace.removeFromCollection([entry.ref])

        let removed = try await storedItem(memo.itemID, in: harness)
        XCTAssertEqual(removed.collectionIDs, [])
        XCTAssertEqual(workspace.entries, [])
        XCTAssertEqual(workspace.actionMessage, "Removed from “Prompts”")
        XCTAssertTrue(workspace.canUndoCollectionChange)
    }

    private func storedItem(_ id: ItemID, in harness: SearchHarness) async throws -> ItemValue {
        let state = try await ContentRepository(controller: harness.controller).recordState(.item(id))
        guard case .item(let value) = state.value else { throw StoreError.corruptStore }
        return value
    }

    /// A clip whose snippet was edited: one item with a history facet and an owned memo facet.
    private func insertOwnedMemo(
        _ text: String, copiedAt: Date, collectionID: CollectionID? = nil, into harness: SearchHarness
    ) async throws -> (history: ContentRef, memo: ContentRef, itemID: ItemID) {
        let capture = try ContentStoreFixtures.capture([[("public.utf8-plain-text", Data(text.utf8))]])
        let itemID = ItemID()
        let body = Data("memo \(text)".utf8)
        let memo = MemoValue(itemID: itemID, title: text, bodyMode: .ownedPlainText, body: body,
                             version: ContentVersion(), digest: ContentDigest.sha256(body))
        let item = ItemValue(id: itemID, sourceApp: "test.source", title: text, captureID: capture.id, memoID: memo.id,
                             collectionIDs: collectionID.map { [$0] } ?? [], historyEligible: true,
                             lastCopiedAt: copiedAt, copyCount: 1)
        try await harness.commit([.insert(.capture(capture)), .insert(.memo(memo)), .insert(.item(item))])
        let memoRef = ContentRef(itemID: itemID, facet: .memo, version: try XCTUnwrap(memo.version),
                                 digest: try XCTUnwrap(memo.digest))
        return (ContentStoreFixtures.ref(item, capture), memoRef, itemID)
    }

    private func insertHistory(
        _ text: String, into harness: SearchHarness
    ) async throws -> (ItemValue, CaptureValue) {
        let capture = try ContentStoreFixtures.capture([[("public.utf8-plain-text", Data(text.utf8))]])
        let item = ContentStoreFixtures.item(capture)
        try await ContentStoreFixtures.insert(item, capture, into: harness.controller)
        return (item, capture)
    }
}

private actor BlockingClipboardRead {
    private var isBlocked = false
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func block() async {
        isBlocked = true
        blockedWaiters.forEach { $0.resume() }
        blockedWaiters.removeAll()
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilBlocked() async {
        if isBlocked { return }
        await withCheckedContinuation { blockedWaiters.append($0) }
    }

    func release() {
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

private actor SearchRefreshCounter {
    private(set) var value = 0

    func increment() { value += 1 }
}
