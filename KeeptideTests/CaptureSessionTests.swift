import AppKit
import CoreText
import ImageIO
import XCTest
@testable import Keeptide

@MainActor
final class CaptureSessionTests: XCTestCase {
    func testRecentWingFollowsAPasteAndRefreshesAfterACopyWhileOpen() async throws {
        let configuration = try makeIsolatedSession()
        let system = FakeDirectPasteSystem()
        system.front = .testHost
        let session = CaptureSession(directPaste: system.system)
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true)
        addTeardownBlock { await session.shutdown() }
        let environment = AppEnvironment(captureSession: session)
        let panel = environment.panelController
        panel.show()
        defer { panel.close() }
        let state = panel.state
        try await SearchTestSupport.waitUntil { state.selection.rows.count >= 2 }
        let newest = state.selection.rows[state.selection.frequentCount]
        let older = state.selection.rows[state.selection.frequentCount + 1]
        state.select(older.id)
        let target = try XCTUnwrap(state.copyTarget)
        await state.act(on: target, mode: .original, delivery: .paste)
        XCTAssertEqual(system.sent, [9])

        panel.show()
        try await SearchTestSupport.waitUntil {
            state.selection.rows.dropFirst(state.selection.frequentCount).first?.ref == older.ref
        }
        let workspace = try XCTUnwrap(session.libraryWorkspace)
        let copied = await workspace.copy(newest.ref)
        XCTAssertEqual(copied, .copied)
        try await SearchTestSupport.waitUntil {
            state.selection.rows.dropFirst(state.selection.frequentCount).first?.ref == newest.ref
        }
        XCTAssertEqual(state.selection.selection, older.ref, "Reordering visible cards should preserve the selection.")
    }

    func testEmptyTypeFilterRefreshesAfterTheUsageMirrorCatchesUp() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true)
        addTeardownBlock { await session.shutdown() }
        let environment = AppEnvironment(captureSession: session)
        let panel = environment.panelController
        panel.show()
        defer { panel.close() }
        let state = panel.state
        try await SearchTestSupport.waitUntil { state.selection.rows.count >= 2 }
        state.toggleKind(.text)
        try await SearchTestSupport.waitUntil { state.selection.isComplete && state.selection.rows.count >= 2 }
        let before = state.selection.rows
        let selected = try XCTUnwrap(before.first)
        let older = try XCTUnwrap(before.last)
        state.select(selected.id)

        let workspace = try XCTUnwrap(session.libraryWorkspace)
        let outcome = await workspace.copy(older.ref)
        XCTAssertEqual(outcome, .copied)
        try await SearchTestSupport.waitUntil { state.selection.rows.first?.ref == older.ref }

        XCTAssertEqual(state.query, "")
        XCTAssertEqual(state.kinds, [.text])
        XCTAssertEqual(Set(state.selection.rows.map(\.ref)), Set(before.map(\.ref)))
        XCTAssertEqual(state.selection.selection, selected.ref, "Activity reordering preserves the chosen card.")
    }

    func testAddingACardWithItsHoverButtonOpensTheQueueBeforeEnqueuing() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true)
        addTeardownBlock { await session.shutdown() }
        let environment = AppEnvironment(captureSession: session)
        let panel = environment.panelController
        let queue = try XCTUnwrap(session.pasteQueue)
        panel.show()
        defer { panel.close() }
        try await SearchTestSupport.waitUntil { panel.state.copyTarget != nil }

        func addButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityIdentifier() == "QuickAccessCardAddToQueue" {
                return button
            }
            for child in view.subviews {
                if let button = addButton(in: child) { return button }
            }
            return nil
        }
        let content = try XCTUnwrap(panel.window?.contentView)
        try await SearchTestSupport.waitUntil { addButton(in: content) != nil }
        let button = try XCTUnwrap(addButton(in: content))
        XCTAssertFalse(queue.isWindowVisible())
        button.performClick(nil)
        XCTAssertTrue(queue.isWindowVisible())
        try await SearchTestSupport.waitUntil { queue.entries.count == 1 }
        XCTAssertEqual(queue.nextEntry?.ref, panel.state.copyTarget?.ref)
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible })
        window.close()
        XCTAssertTrue(queue.entries.isEmpty)
    }

    func testQueueCopyFromQuickAccessUsesTheCardAndNeverCopiesFromTheAppBehindIt() async throws {
        let configuration = try makeIsolatedSession()
        var externalCopies = 0
        var system = DirectPasteSystem.unavailable
        system.frontmostTarget = { .testHost }
        system.canPostEvents = { true }
        system.copySelection = { _ in externalCopies += 1; return true }
        let session = CaptureSession(directPaste: system, sourceApplication: { PasteTarget.testHost.bundleIdentifier })
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true)
        addTeardownBlock { await session.shutdown() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let shortcut = GlobalShortcutCoordinator(preferences: GlobalShortcutPreferences(defaults: defaults),
                                                 shouldInstallHandler: false)
        let environment = AppEnvironment(captureSession: session, queueCopyShortcut: shortcut)
        let queue = try XCTUnwrap(session.pasteQueue)
        let panel = environment.panelController
        panel.show()
        defer { panel.close() }
        try await SearchTestSupport.waitUntil { panel.state.copyTarget != nil && panel.state.selection.rows.count > 1 }
        let selected = try XCTUnwrap(panel.state.copyTarget)
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()
        let queueWindow = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible
        }, "Using the queue shortcut must show its independent window synchronously.")
        addTeardownBlock { queueWindow.close() }
        try await SearchTestSupport.waitUntil { queue.entries.first?.ref == selected.ref }
        XCTAssertFalse(queueWindow.isKeyWindow)
        XCTAssertTrue(queue.isCollecting)
        XCTAssertEqual(externalCopies, 0)

        shortcut.onCopyKeyDown?()
        let other = try XCTUnwrap(panel.state.selection.rows.first { $0.ref != selected.ref })
        panel.state.select(other.id)
        shortcut.onInvoke?()
        shortcut.onCopyKeyDown?()
        panel.window?.orderOut(nil)
        shortcut.onInvoke?()
        XCTAssertEqual(externalCopies, 0)
        panel.show()
        try await SearchTestSupport.waitUntil { panel.isSessionOpen && panel.window?.isVisible == true && panel.state.copyTarget != nil }
        shortcut.onCopyKeyDown?()
        panel.close()
        shortcut.onInvoke?()
        await Task.yield()
        XCTAssertEqual(queue.entries.map(\.ref), [selected.ref])
        XCTAssertEqual(externalCopies, 0)
    }

    func testOpeningTheQueueCollectsCopiesIndependentlyOfQuickAccess() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)
        addTeardownBlock { await session.shutdown() }
        let environment = AppEnvironment(captureSession: session)
        let queue = try XCTUnwrap(session.pasteQueue)
        XCTAssertFalse(queue.isCollecting)

        environment.showPasteQueue()
        let window = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible
        })
        defer { window.close() }
        XCTAssertTrue(queue.isCollecting)
        let quickAccess = environment.panelController
        XCTAssertFalse(quickAccess.window?.isVisible == true)
        quickAccess.show()
        quickAccess.close()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(queue.isCollecting)

        queue.pauseCollecting()
        environment.showPasteQueue()
        XCTAssertFalse(queue.isCollecting, "Raising a visible, paused queue must preserve the user's choice")
        window.close()
        let board = NSPasteboard(name: .init(configuration.pasteboardName))
        board.clearContents()
        board.setString("copied before reopening", forType: .string)
        // Reopen in the same event turn, before the next clipboard poll.
        environment.showPasteQueue()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(queue.isCollecting, "Opening a new queue window resumes ordinary copy collection")
        try await SearchTestSupport.waitUntil { session.recent.first?.title == "copied before reopening" }
        board.clearContents()
        board.setString("copied while visible", forType: .string)
        try await SearchTestSupport.waitUntil { queue.nextEntry?.displayTitle == "copied while visible" }
        XCTAssertEqual(queue.entries.map(\.displayTitle), ["copied while visible"])
    }

    func testCopySelectionShortcutEnqueuesWhileVisibleButNotAfterPanelCloses() async throws {
        let configuration = try makeIsolatedSession()
        let board = NSPasteboard(name: .init(configuration.pasteboardName))
        board.clearContents()
        board.setString("previous clipboard", forType: .string)
        var system = DirectPasteSystem.unavailable
        system.frontmostTarget = { .testHost }
        system.canPostEvents = { true }
        var sent = [pid_t]()
        system.copySelection = { pid in
            sent.append(pid)
            board.clearContents()
            return board.setString("fresh selection", forType: .string)
        }
        let session = CaptureSession(directPaste: system, sourceApplication: { PasteTarget.testHost.bundleIdentifier })
        await session.initialize(testSessionID: configuration.id)
        let environment = AppEnvironment(captureSession: session)
        environment.showPasteQueue()
        let queue = try XCTUnwrap(session.pasteQueue)
        let queueWindow = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible
        })
        defer { queueWindow.close() }
        XCTAssertTrue(queue.isCollecting)
        var messages: [String] = []
        let added = expectation(description: "selection added")
        session.copySelectionToQueue(from: session.queueCopyTarget) { messages.append($0); added.fulfill() }
        await fulfillment(of: [added], timeout: 5)
        XCTAssertEqual(sent, [PasteTarget.testHost.processIdentifier])
        XCTAssertEqual(queue.entries.map(\.displayTitle), ["fresh selection"])
        XCTAssertEqual(queue.entries.map(\.source), [.manual])
        XCTAssertEqual(session.recent.first?.history, queue.entries.first?.ref)
        let firstRef = try XCTUnwrap(queue.entries.first?.ref)
        let addedAgain = expectation(description: "same selection added again")
        session.copySelectionToQueue(from: session.queueCopyTarget) { messages.append($0); addedAgain.fulfill() }
        await fulfillment(of: [addedAgain], timeout: 5)
        XCTAssertEqual(sent, [PasteTarget.testHost.processIdentifier, PasteTarget.testHost.processIdentifier])
        XCTAssertEqual(queue.entries.map(\.displayTitle), ["fresh selection", "fresh selection"])
        XCTAssertEqual(queue.entries.map(\.ref), [firstRef, firstRef])
        XCTAssertEqual(messages, Array(repeating: WorkflowText.value(
            "Added to Paste Queue", "已加入粘贴队列"), count: 2))
        XCTAssertEqual(session.recent.filter { $0.history == firstRef }.count, 1,
                       "Explicit queue duplicates must continue to share one history item.")
        queueWindow.performClose(nil)
        XCTAssertTrue(queue.entries.isEmpty)
        sent.removeAll()
        let closedCompletion = expectation(description: "closed queue does not copy selection")
        session.copySelectionToQueue(from: session.queueCopyTarget) { _ in closedCompletion.fulfill() }
        await fulfillment(of: [closedCompletion], timeout: 5)
        XCTAssertTrue(sent.isEmpty, "A closed queue must not post the system copy-selection keystroke.")
        XCTAssertTrue(queue.entries.isEmpty)
        await session.shutdown()
    }

    func testCopySelectionShortcutShowsTheIndependentQueueWithoutChangingItsPositionOrCollectionChoice() async throws {
        let configuration = try makeIsolatedSession()
        let board = NSPasteboard(name: .init(configuration.pasteboardName))
        board.clearContents()
        board.setString("previous clipboard", forType: .string)
        var selectedText = "first selection"
        var system = DirectPasteSystem.unavailable
        system.frontmostTarget = { .testHost }
        system.canPostEvents = { true }
        var canCopySelection = true
        var copyChangesPasteboard = true
        system.copySelection = { _ in
            guard canCopySelection else { return false }
            guard copyChangesPasteboard else { return true }
            board.clearContents()
            return board.setString(selectedText, forType: .string)
        }
        let session = CaptureSession(
            directPaste: system,
            sourceApplication: { PasteTarget.testHost.bundleIdentifier }
        )
        await session.initialize(testSessionID: configuration.id)
        addTeardownBlock { await session.shutdown() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let shortcut = GlobalShortcutCoordinator(
            preferences: GlobalShortcutPreferences(defaults: defaults),
            shouldInstallHandler: false
        )
        let environment = AppEnvironment(captureSession: session, queueCopyShortcut: shortcut)
        let queue = try XCTUnwrap(session.pasteQueue)
        XCTAssertFalse(NSApp.windows.contains {
            $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible
        })

        let originalKeyWindow = NSApp.keyWindow
        let wasActive = NSApp.isActive
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()
        let queueWindow = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible
        }, "Using the queue shortcut must show its independent window synchronously.")
        addTeardownBlock { queueWindow.close() }
        XCTAssertTrue(queue.isCollecting)
        XCTAssertFalse(queueWindow.isKeyWindow)
        XCTAssertTrue(NSApp.keyWindow === originalKeyWindow)
        XCTAssertEqual(NSApp.isActive, wasActive)

        try await SearchTestSupport.waitUntil {
            queue.entries.map(\.displayTitle) == ["first selection"]
        }
        board.clearContents()
        board.setString("ordinary copy while window open", forType: .string)
        try await SearchTestSupport.waitUntil {
            queue.entries.map(\.displayTitle) == ["first selection", "ordinary copy while window open"]
        }

        let movedOrigin = NSPoint(x: 155, y: 205)
        queueWindow.setFrameOrigin(movedOrigin)
        let movedLeft = queueWindow.frame.minX
        let movedTop = queueWindow.frame.maxY
        queue.pauseCollecting()
        selectedText = "second selection"
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()

        try await SearchTestSupport.waitUntil {
            queue.entries.map(\.displayTitle) == [
                "first selection", "ordinary copy while window open", "second selection",
            ]
                && queueWindow.isVisible
        }
        XCTAssertEqual(queueWindow.frame.minX, movedLeft, accuracy: 1)
        XCTAssertEqual(queueWindow.frame.maxY, movedTop, accuracy: 1)
        XCTAssertFalse(queueWindow.isKeyWindow)
        XCTAssertFalse(queue.isCollecting)

        // Close after the keystroke was posted but before its clipboard change is captured.
        selectedText = "selection from the closed queue"
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()
        queueWindow.performClose(nil)
        try await SearchTestSupport.waitUntil { session.recent.first?.title == "selection from the closed queue" }
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.isCollecting)
        XCTAssertFalse(queueWindow.isVisible)

        selectedText = "new queue selection"
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()
        try await SearchTestSupport.waitUntil { queue.entries.map(\.displayTitle) == ["new queue selection"] }
        XCTAssertTrue(queueWindow.isVisible)
        XCTAssertTrue(queue.isCollecting)

        shortcut.onCopyKeyDown?()
        queueWindow.performClose(nil)
        shortcut.onInvoke?()
        XCTAssertFalse(queueWindow.isVisible, "Releasing a shortcut started in a closed queue must not reopen it.")
        XCTAssertTrue(queue.entries.isEmpty)

        // A normal copy after the queue window closes belongs to recent history only. It must not
        // repopulate the closed queue or leave the stale item available to ordinary Command-V.
        board.clearContents()
        board.setString("ordinary copy after queue close", forType: .string)
        try await SearchTestSupport.waitUntil {
            session.recent.first?.title == "ordinary copy after queue close"
        }
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.isCollecting)

        copyChangesPasteboard = false
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()
        XCTAssertTrue(queueWindow.isVisible)
        try await SearchTestSupport.waitUntil { !queueWindow.isVisible }
        XCTAssertFalse(queue.isCollecting,
                       "All failed requests from the same opening must close their shared empty queue.")
        copyChangesPasteboard = true

        canCopySelection = false
        shortcut.onCopyKeyDown?()
        shortcut.onInvoke?()
        XCTAssertFalse(queueWindow.isVisible, "An unsuccessful first copy must not leave an empty collector open.")
        XCTAssertFalse(queue.isCollecting)
    }

    func testInitializedTestSessionBuildsSearchIndex() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)
        let service = try XCTUnwrap(session.searchService)
        let indexFile = configuration.directory.appendingPathComponent("Search/\(SQLiteSearchIndex.fileName)")

        try await SearchTestSupport.waitUntil {
            guard FileManager.default.fileExists(atPath: indexFile.path) else { return false }
            return try await lastSearchPage(service, "").indexState == .ready
        }
        await session.shutdown()

        XCTAssertNil(session.searchService)
        let reopened = try SQLiteSearchIndex(directory: configuration.directory.appendingPathComponent("Search"))
        defer { reopened.close() }
        XCTAssertEqual(try reopened.metadata()?.state, .ready)
    }

    func testSearchIndexFailureDoesNotPreventCapture() async throws {
        let configuration = try makeIsolatedSession()
        try FileManager.default.createDirectory(at: configuration.directory, withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: configuration.directory.appendingPathComponent("Search"))
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)

        let page = try await lastSearchPage(try XCTUnwrap(session.searchService), "anything")

        XCTAssertTrue(session.isReady)
        XCTAssertEqual(page.indexState, .unavailable)
        XCTAssertEqual(page.results, [])
        await session.shutdown()
    }

    func testInitializedSessionProvidesPasteServicesUntilShutdown() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        let changes = CallCounter()
        session.onServicesChanged = { changes.count += 1 }
        await session.initialize(testSessionID: configuration.id)

        XCTAssertNotNil(session.pasteService)
        XCTAssertNotNil(session.previewService)
        XCTAssertNotNil(session.contentRepository)
        XCTAssertNotNil(session.usageStore)
        XCTAssertNotNil(session.derivedText)
        XCTAssertNotNil(session.existingImages)
        XCTAssertEqual(changes.count, 1)

        await session.shutdown()
        XCTAssertNil(session.pasteService)
        XCTAssertNil(session.previewService)
        XCTAssertNil(session.contentRepository)
        XCTAssertNil(session.usageStore)
        XCTAssertNil(session.derivedText)
        XCTAssertNil(session.existingImages)
        XCTAssertEqual(changes.count, 2)
    }

    func testPhysicalQueueQAPreparesOnlyStoreBackedAAndCEntries() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)
        let environment = AppEnvironment(captureSession: session)
        environment.showPasteQueue()
        let queueWindow = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible
        })
        defer { queueWindow.close() }

        let prepared = await session.preparePhysicalQueueQA()
        XCTAssertTrue(prepared)
        let queue = try XCTUnwrap(session.pasteQueue)
        XCTAssertEqual(queue.entries.map(\.displayTitle), ["A", "C"])
        XCTAssertEqual(queue.entries.map(\.expectedMemoKind), [.plainText, .plainText])
        let library = try XCTUnwrap(session.libraryService)
        var bodies: [String?] = []
        for entry in queue.entries {
            bodies.append(try await library.editingSnapshot(entry.ref).body)
        }
        XCTAssertEqual(bodies, ["A", "C"])
        let duplicate = await session.preparePhysicalQueueQA()
        XCTAssertFalse(duplicate, "A second call must not duplicate an active queue")

        await session.shutdown()
    }

    func testQueueRefusesAMemoWhoseKindAndFingerprintChangedWithoutWritingClipboard() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)
        let environment = AppEnvironment(captureSession: session)
        environment.showPasteQueue()
        let queueWindow = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "KeeptidePasteQueuePanel" && $0.isVisible
        })
        defer { queueWindow.close() }
        let library = try XCTUnwrap(session.libraryService)
        let queue = try XCTUnwrap(session.pasteQueue)
        let coordinator = try XCTUnwrap(session.pasteQueueCoordinator)
        let board = NSPasteboard(name: .init(configuration.pasteboardName))
        board.clearContents()

        let ref = try await library.create(MemoDraft(
            title: "Queued template", body: "Summarize {{material}}", kind: .promptTemplate
        ))
        let snapshot = try await library.editingSnapshot(ref)
        let entry = PasteQueueEntry(
            storeIdentity: queue.storeIdentity, ref: ref,
            expectedKind: .text, expectedMemoKind: snapshot.kind,
            memoFingerprint: snapshot.memoFingerprint, source: .manual
        )
        queue.enqueue(entry)
        _ = try await library.commit(MemoEdit(
            title: snapshot.title, kind: .plainText, languageHint: snapshot.languageHint,
            note: snapshot.note, expectedMemoFingerprint: snapshot.memoFingerprint
        ), base: ref)
        let changed = try await library.editingSnapshot(ref)
        XCTAssertEqual(changed.kind, .plainText)
        XCTAssertNotEqual(changed.memoFingerprint, snapshot.memoFingerprint)
        let changeCount = board.changeCount

        await coordinator.take(entryID: entry.id, action: .copy, target: nil)

        XCTAssertEqual(board.changeCount, changeCount)
        XCTAssertNil(board.string(forType: .string))
        XCTAssertEqual(queue.entries.map(\.id), [entry.id])
        XCTAssertEqual(queue.phase, .paused(.refused(.stale), entryID: entry.id))
        await session.shutdown()
    }

    func testReopeningCaptureSessionMakesOldQueueAndTemplateUseHarmless() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)
        let library = try XCTUnwrap(session.libraryService)
        let environment = AppEnvironment(captureSession: session)
        environment.showPasteQueue()
        defer { withExtendedLifetime(environment) {} }
        let oldQueue = try XCTUnwrap(session.pasteQueue)
        let oldCoordinator = try XCTUnwrap(session.pasteQueueCoordinator)
        let oldTemplate = try XCTUnwrap(session.templateUseCoordinator)
        let board = NSPasteboard(name: .init(configuration.pasteboardName))
        board.clearContents()

        let ref = try await library.create(MemoDraft(
            title: "Queued template", body: "Hello {{name}}", kind: .promptTemplate
        ))
        let snapshot = try await library.editingSnapshot(ref)
        let entry = PasteQueueEntry(
            storeIdentity: oldQueue.storeIdentity, ref: ref,
            expectedKind: .text, expectedMemoKind: snapshot.kind,
            memoFingerprint: snapshot.memoFingerprint, source: .manual
        )
        oldQueue.enqueue(entry)
        await oldCoordinator.take(entryID: entry.id, action: .copy, target: nil)
        try await SearchTestSupport.waitUntil {
            if case .filling = oldTemplate.phase { return true }
            return false
        }
        oldTemplate.setValue("private value", for: "name")

        await session.shutdown()
        XCTAssertEqual(oldQueue.phase, .inactive)
        XCTAssertTrue(oldQueue.entries.isEmpty)
        XCTAssertEqual(oldTemplate.phase, .idle)
        let changeCount = board.changeCount

        await session.initialize(testSessionID: configuration.id)
        let reopenedQueue = try XCTUnwrap(session.pasteQueue)
        XCTAssertFalse(reopenedQueue === oldQueue)
        XCTAssertTrue(reopenedQueue.entries.isEmpty)

        // References retained by a closing window or delayed callback cannot revive either old workflow.
        await oldCoordinator.take(entryID: entry.id, action: .copy, target: nil)
        oldTemplate.setValue("late value", for: "name")
        await oldTemplate.submit()

        XCTAssertEqual(board.changeCount, changeCount)
        XCTAssertNil(board.string(forType: .string))
        XCTAssertTrue(oldQueue.entries.isEmpty)
        XCTAssertTrue(reopenedQueue.entries.isEmpty)
        await session.shutdown()
    }

    func testTextIsRecognizedInAnImageTheSessionKept() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        await session.initialize(testSessionID: configuration.id)
        let derivedText = try XCTUnwrap(session.derivedText)
        // A screenshot drawn here, then a line of text.
        clipboard.copies = [[CapturedRepresentation(typeIdentifier: "public.png", bytes: try Self.screenshot([
            "The quarterly report is due Friday. Finance needs",
            "the numbers by noon so the board pack can go out.",
        ]))]]
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 2 }
        let image = try XCTUnwrap(session.recent.first { $0.kind == .image }?.history)
        let text = try XCTUnwrap(session.recent.first { $0.kind != .image }?.history)

        derivedText.extractText(from: image, keepingLineBreaks: false)
        derivedText.extractText(from: text, keepingLineBreaks: false)

        // Vision's first run in a process loads its model.
        await waitUntil("both have ended", timeout: .seconds(120)) {
            guard let recognized = derivedText.outcome(for: image, operation: .extractText),
                  derivedText.outcome(for: text, operation: .extractText) != nil else { return false }
            if case .saving = recognized { return false }
            return true
        }
        guard case .saved(let saved)? = derivedText.outcome(for: image, operation: .extractText) else {
            return XCTFail("\(String(describing: derivedText.outcome(for: image, operation: .extractText)))")
        }
        XCTAssertTrue(saved.text.contains("quarterly report"), saved.text)
        XCTAssertTrue(saved.text.contains("board pack"), saved.text)
        XCTAssertEqual(derivedText.outcome(for: text, operation: .extractText),
                       .failed(GenerationError(kind: .contentUnavailable, message: "This image couldn't be read.")),
                       "A text clip has no image to read")
        await session.shutdown()
    }

    func testRecognizeExistingImagesReadsTheLibrarysImagesInTheLayoutSettingsGives() async throws {
        let (session, recognizer, image) = try await makeSessionWithAnImage()
        let recognition = try XCTUnwrap(session.existingImages)
        let derivedText = try XCTUnwrap(session.derivedText)
        session.keepsLineBreaks = { false }
        await recognition.refreshCount()
        XCTAssertEqual(recognition.count, .counted(1))

        recognition.start()

        let source = try await started(recognizer, 0)
        XCTAssertEqual(recognizer.layouts, [false], "In the layout Settings gives as it is read")
        source.send(.started(GenerationInfo(engine: "On this Mac", model: "test")), .delta("Synthetic notes"),
                    .finished(.completed))
        await waitUntil("the run ends") { recognition.phase == .idle }
        let kept = await derivedText.savedResult(for: image, operation: .extractText)
        XCTAssertEqual(kept?.text, "Synthetic notes")
        XCTAssertEqual(kept?.keepsLineBreaks, false)
        await waitUntil("counted again") { recognition.count == .counted(0) }
        await session.shutdown()
    }

    func testShuttingDownStopsARunReadingTheLibrarysImagesAndNothingMoreIsRead() async throws {
        let (session, recognizer, _) = try await makeSessionWithAnImage()
        let recognition = try XCTUnwrap(session.existingImages)
        recognition.start()
        let source = try await started(recognizer, 0)

        await session.shutdown()

        XCTAssertTrue(source.wasCancelled)
        XCTAssertNil(session.existingImages)
        await waitUntil("the run ends") { recognition.phase == .idle }
        recognition.start()
        XCTAssertEqual(recognition.phase, .idle, "Nothing more is read once the library closes")
        XCTAssertNil(recognizer.source(1))
    }

    func testALibraryTheAppsSessionOpensAsksBeforeARequestGoesToACloudModel() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        addTeardownBlock { await session.shutdown() }
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                              list: ProvidersStandIn().list)
        _ = try await connections.keep(ProviderListing(key: APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd"),
                                                       provider: .anthropic, models: [], listed: Date()))
        // The app's environment gives its session what Settings › AI says before the session opens its library.
        let environment = AppEnvironment(captureSession: session, cloudConnections: connections)
        await session.initialize(testSessionID: configuration.id)
        clipboard.copies = [[CapturedRepresentation(typeIdentifier: "public.utf8-plain-text",
                                                    bytes: Data("Quarterly plan".utf8))]]
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        let ref = try XCTUnwrap(session.recent.first?.history)
        let derivedText = try XCTUnwrap(session.derivedText)
        let cloud = SendingImageTranslator()

        XCTAssertNil(derivedText.translate(ref, to: Locale.Language(identifier: "fr"), using: cloud))

        await waitUntil("the person is asked") { derivedText.question(for: ref, operation: .translate) != nil }
        XCTAssertNil(derivedText.job(for: ref, operation: .translate), "Nothing starts before the person answers")
        XCTAssertNil(cloud.text.request(0))
        withExtendedLifetime(environment) {}
    }

    func testQuickAccessTranslatesWithTheCloudModelSettingsChoseOnceThePersonSendsIt() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        addTeardownBlock { await session.shutdown() }
        // Synthetic providers answer on this Mac; the key is synthetic and kept in memory.
        let connections = ProviderConnections(defaults: defaults, services: .inMemory(syntheticProviders: true))
        _ = try await connections.keep(try await connections.connect(
            APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd"), to: .anthropic))
        let choices = CloudModelPreferences(defaults: defaults)
        choices.setEngine(.cloud(.anthropic), for: .translate)
        XCTAssertTrue(choices.setModel("claude-haiku-5-5", for: .translate, from: .anthropic))
        let environment = AppEnvironment(captureSession: session, cloudConnections: connections, cloudChoices: choices)
        await session.initialize(testSessionID: configuration.id)
        // The engines go by the same choices and keys the question does.
        XCTAssertTrue(session.requestEngines?.preferences === choices)
        XCTAssertTrue(session.requestEngines?.connections === connections)
        clipboard.copies = [[CapturedRepresentation(typeIdentifier: "public.utf8-plain-text",
                                                    bytes: Data("Quarterly plan".utf8))]]
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        let state = QuickAccessState(services: { session.quickAccessServices })
        state.open()
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 1 }

        state.chooseTranslationLanguage("fr")

        await waitUntil("the person is asked") { state.shownQuestion != nil }
        XCTAssertEqual(state.shownQuestion?.title, "Send this text to Anthropic?")
        state.answerQuestionByDefault()
        await waitUntil("the translation is kept") {
            state.translationColumnResult?.text == "Synthetic translation: Quarterly plan"
        }
        await waitUntil("the request is counted") { choices.usage(asOf: Date()).requests == 1 }
        XCTAssertFalse(choices.needsAsking(before: .text, to: .anthropic), "Don't ask again was on")
        // Named for the model that made it, whatever Settings chooses next.
        choices.setEngine(.onThisMac, for: .translate)
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"))
        // With menus offer the same engines, and a provider chosen there gives the model chosen for the task.
        let services = try XCTUnwrap(session.quickAccessServices)
        XCTAssertEqual(services.engineChoices?(.translate).map(\.title), ["On This Mac", "Claude Haiku 5.5"])
        XCTAssertEqual(services.offersEngineChoice?(.translate), true)
        // The Library's column makes its own requests with the same engines.
        let library = try XCTUnwrap(session.libraryResultColumnServices(preferences: nil, announce: { _ in }))
        let requestEngine = try XCTUnwrap(library.requestEngine, "The library's requests go where Settings says")
        XCTAssertNil(try requestEngine(.translate).get(), "Settings now chooses this Mac")
        let libraryChosen = try XCTUnwrap(try library.providerEngine?(.translate, .anthropic).get()
                                              as? any SendingEngine)
        XCTAssertEqual(libraryChosen.model.id, "claude-haiku-5-5")
        // Its With menus offer the same engines.
        XCTAssertEqual(library.engineChoices?(.translate).map(\.title), ["On This Mac", "Claude Haiku 5.5"])
        XCTAssertEqual(library.offersEngineChoice?(.translate), true)
        let chosen = try XCTUnwrap(try services.providerEngine?(.translate, .anthropic).get() as? any SendingEngine)
        XCTAssertEqual(chosen.model.id, "claude-haiku-5-5")

        await session.shutdown()

        XCTAssertNil(session.requestEngines, "Gone with the library")
        withExtendedLifetime(environment) {}
    }

    func testASessionOpenedBeforeItIsGivenWhatToAskWithSendsNothingToACloudModel() async throws {
        let configuration = try makeIsolatedSession()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults),
                                     clipboardReader: SessionClipboard())
        addTeardownBlock { await session.shutdown() }
        await session.initialize(testSessionID: configuration.id)

        // Wrapped once its library is open: the library opened with nothing to ask with.
        let environment = AppEnvironment(captureSession: session)

        XCTAssertNil(session.requestEngines)
        let services = try XCTUnwrap(session.quickAccessServices, "The library is open")
        XCTAssertNil(services.requestEngine, "Every request is made on this Mac")
        XCTAssertNil(services.engineChoices, "No With menu is offered")
        XCTAssertNil(services.offersEngineChoice)
        let library = try XCTUnwrap(session.libraryResultColumnServices(preferences: nil, announce: { _ in }))
        XCTAssertNil(library.requestEngine, "The library makes every request on this Mac too")
        XCTAssertNil(library.providerEngine)
        XCTAssertNil(library.engineChoices, "Nor does it offer a With menu")
        XCTAssertNil(library.offersEngineChoice)
        XCTAssertNil(services.providerEngine)
        withExtendedLifetime(environment) {}
    }

    func testClearingSavedResultsRemovesThemAndHasWhatShowedThemForgetThem() async throws {
        let (session, recognizer, image) = try await makeSessionWithAnImage()
        let derivedText = try XCTUnwrap(session.derivedText)
        let clearing = try XCTUnwrap(session.savedResults)
        var heard = 0
        session.onSavedResultsCleared = { heard += 1 }
        derivedText.extractText(from: image, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac", model: "test")),
                                              .delta("Quarterly plan due Friday"), .finished(.completed))
        await waitUntil("the text is saved") {
            if case .saved? = derivedText.outcome(for: image, operation: .extractText) { true } else { false }
        }
        await session.existingImages?.refreshCount()
        XCTAssertEqual(session.existingImages?.remaining, 0, "Its text is kept")
        // The library's row says the image's text, as search keeps it.
        func rowText() throws -> String {
            let row = try XCTUnwrap(session.libraryWorkspace?.entries.first { $0.ref.itemID == image.itemID },
                                    "The image's row is there")
            return row.snippet ?? ""
        }
        await session.libraryWorkspace?.reload()
        let shown = try rowText()
        XCTAssertTrue(shown.contains("Quarterly plan"), shown)

        clearing.start()

        await waitUntil("it cleared") { clearing.phase == .cleared(1) }
        XCTAssertNil(derivedText.outcome(for: image, operation: .extractText), "What it made doesn't show")
        let kept = await derivedText.savedResult(for: image, operation: .extractText)
        XCTAssertNil(kept)
        XCTAssertEqual(derivedText.clearedResults, 1)
        XCTAssertEqual(heard, 1, "Quick access hears it")
        XCTAssertEqual(session.existingImages?.remaining, 1, "Counted again, the image has no text kept")
        let row = try rowText()
        XCTAssertFalse(row.contains("Quarterly plan"), "Nor does its row say it: \(row)")
        // Asked for again, the image is read again.
        derivedText.extractTextUnlessMade(from: image, keepingLineBreaks: true)
        _ = try await started(recognizer, 1)
    }

    /// A session whose library recognizes text with a recognizer the test drives, holding one image just copied.
    private func makeSessionWithAnImage() async throws -> (CaptureSession, ScriptedRecognizer, ContentRef) {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let recognizer = ScriptedRecognizer()
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard,
                                     recognizer: recognizer)
        addTeardownBlock { await session.shutdown() }
        await session.initialize(testSessionID: configuration.id)
        clipboard.copies = [[CapturedRepresentation(typeIdentifier: "public.png",
                                                    bytes: try Self.screenshot(["Synthetic notes"]))]]
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        return (session, recognizer, try XCTUnwrap(session.recent.first?.history))
    }

    /// The recognizer's `index`th source, once its job has started reading it.
    private func started(_ recognizer: ScriptedRecognizer, _ index: Int) async throws -> ControlledSource {
        await waitUntil("source \(index) is read") { (recognizer.source(index)?.startCount ?? 0) > 0 }
        return try XCTUnwrap(recognizer.source(index))
    }

    /// A PNG of `lines` in dark grey on white, drawn with Core Text.
    private static func screenshot(_ lines: [String]) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1400, height: 700, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1400, height: 700))
        let font = CTFontCreateWithName("Helvetica" as CFString, 30, nil)
        for (index, line) in lines.enumerated() {
            let text = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.1, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 40, y: 640 - CGFloat(index) * 40)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testANewImageIsRecognizedWhereExtractTextAutomaticallyIsOnUntilItIsTurnedOff() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let recognizer = ScriptedRecognizer()
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard,
                                     recognizer: recognizer)
        let preferences = QuickAccessPreferences(defaults: defaults)
        let environment = AppEnvironment(captureSession: session, quickAccessPreferences: preferences)
        await session.initialize(testSessionID: configuration.id)
        func copy(_ type: String, _ bytes: Data) async throws {
            let count = session.recent.count
            clipboard.copies.append([CapturedRepresentation(typeIdentifier: type, bytes: bytes)])
            clipboard.changeCount += 1
            try await SearchTestSupport.waitUntil { session.recent.count == count + 1 }
        }

        // While Extract text automatically is off, an image's text is recognized only when asked.
        try await copy("public.png", Data([1, 2, 3]))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(0))
        // Turned on, an image copied is read in the background, in the layout Settings gives; a text isn't.
        preferences.keepsLineBreaks = false
        preferences.extractsTextAutomatically = true
        try await copy("public.utf8-plain-text", Data("Plain note".utf8))
        try await copy("public.png", Data([1, 2, 4]))
        try await SearchTestSupport.waitUntil { (recognizer.source(0)?.startCount ?? 0) > 0 }
        let background = try XCTUnwrap(recognizer.source(0))
        XCTAssertEqual(recognizer.layouts, [false])
        let image = try XCTUnwrap(session.recent.first?.history)
        XCTAssertEqual(session.derivedText?.job(for: image, operation: .extractText)?.priority, .automatic)

        // Turned off, what it started stops.
        preferences.extractsTextAutomatically = false

        XCTAssertTrue(background.wasCancelled)
        withExtendedLifetime(environment) {}
    }

    func testTextCopiedInAnotherLanguageIsTranslatedWhereTranslateAutomaticallyIsOn() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard,
                                     translator: translator)
        var automatic: (fixed: String?, lastUsed: String?)?
        session.automaticTranslation = { automatic }
        await session.initialize(testSessionID: configuration.id)
        func copy(_ text: String) {
            clipboard.copies.append([CapturedRepresentation(typeIdentifier: "public.utf8-plain-text", bytes: Data(text.utf8))])
            clipboard.changeCount += 1
        }
        let french = "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."

        // While Translate automatically is off, text is translated only when asked.
        copy(french)
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(0))
        // Turned on, text copied is translated, a clip copied again as much as a new one.
        automatic = (nil, "zh-Hans")
        copy(french)
        let engine = try await startedTranslation(translator, 0)
        let clip = try XCTUnwrap(session.recent.first?.history)
        XCTAssertEqual(session.derivedText?.job(for: clip, operation: .translate)?.priority, .automatic)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "zh-Hans-CN"))
        engine.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度报告将于周五提交。"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            guard case .saved? = session.derivedText?.outcome(for: clip, operation: .translate) else { return false }
            return true
        }
        // Copied again once its translation is kept, it isn't translated again; nor is an image, which has no text
        // to translate until it is recognized.
        let reads = clipboard.readsStarted
        copy(french)
        try await SearchTestSupport.waitUntil { clipboard.readsStarted > reads }
        clipboard.copies.append([CapturedRepresentation(typeIdentifier: "public.png", bytes: try Self.screenshot([
            "Le rapport trimestriel est attendu vendredi.",
        ]))])
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 2 }
        copy("The quarterly report is due on Friday, with the final numbers from every team.")
        try await SearchTestSupport.waitUntil { session.recent.count == 3 }
        _ = try await startedTranslation(translator, 1)
        let text = try await translator.request(1)?.text()
        XCTAssertEqual(text, "The quarterly report is due on Friday, with the final numbers from every team.",
                       "Only the new text is translated")
        await session.shutdown()
    }

    func testALinkCopiedHasItsPagesPreviewLoaded() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        let loader = FakeLinkLoader()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Keeptide-copied-links-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let center = LinkPreviewCenter(loader: loader, store: LinkPreviewStore(directory: directory), isEnabled: { true })
        session.linkPreviews = center
        await session.initialize(testSessionID: configuration.id)
        // Quick access asks the same for the cards it frames.
        XCTAssertIdentical(session.quickAccessServices?.linkPreviews, center)
        func copy(_ representations: [(String, String)]) {
            clipboard.copies.append(representations.map {
                CapturedRepresentation(typeIdentifier: $0.0, bytes: Data($0.1.utf8))
            })
            clipboard.changeCount += 1
        }

        // Text with a link among other words isn't a link to load.
        copy([("public.utf8-plain-text", "See https://example.com/written for the details")])
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        try await Task.sleep(for: .milliseconds(200))
        var requested = await loader.requested
        XCTAssertEqual(requested, [])
        // A link copied is loaded at once.
        let address = "https://example.com/copied"
        copy([("public.url", address), ("public.utf8-plain-text", address)])
        try await SearchTestSupport.waitUntil { await loader.requested == [address] }
        // So is text that is one web address and nothing else, as a web page's copy button gives a link.
        let written = "https://example.com/written"
        copy([("public.utf8-plain-text", "  \(written)\n")])
        try await SearchTestSupport.waitUntil { await loader.requested == [address, written] }
        requested = await loader.requested
        XCTAssertEqual(requested, [address, written])
        XCTAssertEqual(session.recent.first?.kind, .url)
        await session.shutdown()
    }

    func testATextLinkCopiedBeforeTheLibraryCountsThemStaysTextAndLoadsNothing() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        // As if the library began to count text links after this copy.
        defaults.set(Date(timeIntervalSinceNow: 3_600), forKey: CapturePreferences.textLinksSinceKey)
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        let loader = FakeLinkLoader()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Keeptide-earlier-links-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        session.linkPreviews = LinkPreviewCenter(loader: loader, store: LinkPreviewStore(directory: directory),
                                                 isEnabled: { true })
        await session.initialize(testSessionID: configuration.id)

        clipboard.copies.append([CapturedRepresentation(typeIdentifier: "public.utf8-plain-text",
                                                        bytes: Data("https://example.com/earlier".utf8))])
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(session.recent.first?.kind, .text)
        let requested = await loader.requested
        XCTAssertEqual(requested, [])
        await session.shutdown()
    }

    func testQuickAccessServicesReadUsesFromTheSessionsStore() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)

        // The strip's frequent wing reads the very store that the session's copies and pastes record uses in.
        let usage = try XCTUnwrap(session.quickAccessServices?.usage as? LocalUsageStore)
        XCTAssertTrue(usage === session.usageStore)

        await session.shutdown()
        XCTAssertNil(session.quickAccessServices)
    }

    #if DEBUG
    func testSyntheticSeedListsClipsNewestFirst() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true)

        XCTAssertEqual(session.recent.map(\.title), [
            "Synthetic alpha note", "echo synthetic-beta", "set -e", "合成中文剪贴板条目，用于快捷面板测试",
            "https://example.com/synthetic", "Synthetic rich text", "Copied content",
        ])
        XCTAssertEqual(session.recent.map(\.kind), [.text, .text, .text, .text, .url, .text, .image])
        await session.shutdown()
    }

    func testLibraryCopyRecordsAUseReceipt() async throws {
        let configuration = try makeIsolatedSession()
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true)
        let ref = try XCTUnwrap(session.recent.first?.history)
        let workspace = try XCTUnwrap(session.libraryWorkspace)

        await workspace.open(ref)
        _ = await workspace.copyCurrent()

        XCTAssertEqual(workspace.actionMessage, "Copied")
        let board = NSPasteboard(name: .init(configuration.pasteboardName))
        XCTAssertEqual(board.string(forType: .string), "Synthetic alpha note")
        let usage = try XCTUnwrap(session.usageStore)
        // The receipt is stored after the copy reports success, without delaying it.
        try await SearchTestSupport.waitUntil { try await usage.summaries(for: [ref]).map(\.useCount) == [1] }
        await session.shutdown()
    }

    #endif

    func testTestSessionsPasteOnlyIntoTheSystemTestHost() async throws {
        let configuration = try makeIsolatedSession()
        let system = FakeDirectPasteSystem()
        let session = CaptureSession(directPaste: system.system)
        await session.initialize(testSessionID: configuration.id)
        let paste = try XCTUnwrap(session.pasteService)

        // TextEdit would paste from the general clipboard, not from the session's.
        XCTAssertEqual(paste.availability(for: paste.beginSession()), .copy(.testSessionTarget))
        system.front = .testHost
        XCTAssertEqual(paste.availability(for: paste.beginSession()), .paste(.testHost))
        await session.shutdown()
    }

    func testLibraryCopiesNeverPasteEvenWithATerminalInFront() async throws {
        let configuration = try makeIsolatedSession()
        let system = FakeDirectPasteSystem()
        system.front = .terminal
        // The terminal is in front as the library opens, and stays there.
        let session = CaptureSession(directPaste: system.system)
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true)
        let workspace = try XCTUnwrap(session.libraryWorkspace)
        // One line and a trailing newline: a terminal would take it as a command that needs no review, so a library
        // that pasted would send ⌘V here.
        let clip = try XCTUnwrap(session.recent.first { $0.title == "echo synthetic-beta" }?.history)

        await workspace.open(clip)
        _ = await workspace.copyCurrent()

        // The clip is copied as captured: it is not made a command for the terminal, which would drop its trailing
        // newline.
        XCTAssertEqual(workspace.actionMessage, "Copied")
        XCTAssertEqual(NSPasteboard(name: .init(configuration.pasteboardName)).string(forType: .string),
                       "echo synthetic-beta\n")
        XCTAssertEqual(system.sent, [])
        // The front window is never read for the library.
        XCTAssertEqual(system.probes, 0)
        await session.shutdown()
    }

    #if DEBUG
    func testManualPasteQASeedsAreHarmlessAndCoverTheChecklist() throws {
        let clips = ManualPasteQASession.clips()
        XCTAssertEqual(clips.count, 6)
        let texts = try clips.map { clip in
            String(decoding: try XCTUnwrap(clip.first { $0.0 == "public.utf8-plain-text" }).1, as: UTF8.self)
        }

        // Harmless in a terminal: the commands, the clips of ASCII plain text alone, only echo, and no clip's text
        // has anything else a shell acts on.
        let commands = texts.indices.filter { clips[$0].count == 1 && texts[$0].allSatisfy(\.isASCII) }
            .map { texts[$0] }
        XCTAssertEqual(commands.count, 3)
        for line in commands.flatMap({ $0.split(whereSeparator: \.isNewline) }) {
            XCTAssertTrue(line.drop { $0 == "\t" }.hasPrefix("echo "), String(line))
        }
        for text in texts {
            XCTAssertFalse(text.contains { ";|&$`<>()\\".contains($0) }, text)
        }

        // The checklist. The newest clip, which the panel opens on, is a single line.
        XCTAssertEqual(texts.last, commands.last)
        XCTAssertFalse(try XCTUnwrap(commands.last).contains(where: \.isNewline))
        XCTAssertTrue(commands.contains { $0.hasSuffix("\n") && !$0.dropLast().contains(where: \.isNewline) })
        XCTAssertTrue(commands.contains { $0.dropLast().contains(where: \.isNewline) && $0.contains("\t") })
        XCTAssertTrue(texts.contains { text in
            text.count >= 200 && text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        })
        XCTAssertTrue(clips.contains { $0.map { $0.0 } == ["public.rtf", "public.utf8-plain-text"] })
        let link = try XCTUnwrap(clips.first { $0.first?.0 == "public.url" })
        XCTAssertEqual(link.map { $0.0 }, ["public.url", "public.utf8-plain-text"])
        XCTAssertEqual(link.first?.1, link.last?.1)
        XCTAssertEqual(URL(string: String(decoding: link[0].1, as: UTF8.self))?.host(), "example.com")
    }

    func testManualPasteQASeedsGoIntoALibraryNewestFirst() async throws {
        let fixture = try PasteFixture(self)

        try await SyntheticClipSeeder.seed(ManualPasteQASession.clips(), into: fixture.controller)

        let recent = try await ContentRepository(controller: fixture.controller).recent(limit: 10)
            .filter { $0.history != nil }
        // The panel opens on the newest clip: the single-line command.
        XCTAssertEqual(recent.first?.title, "echo keeptide-qa-single")
        XCTAssertEqual(recent.map(\.kind), [.text, .text, .text, .text, .text, .url])
    }

    #endif

    func testChoosingALibraryOpensNothingAndATestSessionWinsOverQA() throws {
        let userLibrary = URL(fileURLWithPath: "/synthetic/Application Support/Keeptide/Library", isDirectory: true)
        var lookups = 0
        // As outside a test process, where the user's library may be chosen.
        func choose(_ testSessionID: UUID?, manualPasteQA: Bool) throws -> CaptureLibrary? {
            try CaptureLibrary.choose(testSessionID: testSessionID, manualPasteQA: manualPasteQA, isRunningTests: false,
                                      userLibrary: { lookups += 1; return userLibrary }())
        }
        let id = UUID()
        let configuration = CaptureTestConfiguration(id: id)

        // A test session wins over QA. It records, and pastes only into the system test host.
        for manualPasteQA in [false, true] {
            let library = try XCTUnwrap(choose(id, manualPasteQA: manualPasteQA))
            guard case .test(let chosen) = library else { return XCTFail("Chose \(library)") }
            XCTAssertEqual(chosen.id, id)
            XCTAssertEqual(library.directory, configuration.directory)
            XCTAssertEqual(library.preferencesSuite, configuration.preferencesSuite)
            XCTAssertEqual(library.directPasteOnlyTo, CaptureTestConfiguration.systemTestHostBundleIdentifier)
            XCTAssertTrue(library.recordsClipboard)
        }
        #if DEBUG
        // QA only with its flag: a folder and preferences of its own, no recording, and the user's library is not even
        // looked up.
        let qaLibrary = try XCTUnwrap(choose(nil, manualPasteQA: true))
        guard case .manualPasteQA(let qa) = qaLibrary else { return XCTFail("Chose \(qaLibrary)") }
        XCTAssertEqual(qaLibrary.directory, qa.directory)
        XCTAssertEqual(qaLibrary.preferencesSuite, qa.preferencesSuite)
        XCTAssertNil(qaLibrary.directPasteOnlyTo)
        XCTAssertFalse(qaLibrary.recordsClipboard)
        XCTAssertEqual(lookups, 0)
        #else
        // Release excludes manual QA, even if a caller supplies its launch flag.
        XCTAssertNil(try choose(nil, manualPasteQA: true))
        XCTAssertEqual(lookups, 0)
        #endif
        // Otherwise the user's library, with the standard defaults.
        let user = try XCTUnwrap(choose(nil, manualPasteQA: false))
        guard case .user = user else { return XCTFail("Chose \(user)") }
        XCTAssertEqual(user.directory, userLibrary)
        XCTAssertNil(user.preferencesSuite)
        XCTAssertNil(user.directPasteOnlyTo)
        XCTAssertTrue(user.recordsClipboard)
        XCTAssertEqual(lookups, 1)
    }

    func testATestProcessNeverChoosesTheUsersLibrary() throws {
        let userLibrary = URL(fileURLWithPath: "/synthetic/Application Support/Keeptide/Library", isDirectory: true)
        var lookups = 0

        // XCTest runs in this process, as in the app that hosts the unit tests: the user's library, which records the
        // general clipboard, is not chosen, nor even looked up, so nothing opens.
        XCTAssertNil(try CaptureLibrary.choose(testSessionID: nil, manualPasteQA: false,
                                               userLibrary: { lookups += 1; return userLibrary }()))
        XCTAssertNil(try CaptureLibrary.choose(testSessionID: nil, manualPasteQA: false, isRunningTests: true,
                                               userLibrary: { lookups += 1; return userLibrary }()))
        XCTAssertEqual(lookups, 0)
        // A UI test session's library, which records only the session's named clipboard, is chosen as ever.
        let id = UUID()
        let library = try XCTUnwrap(CaptureLibrary.choose(testSessionID: id, manualPasteQA: false,
                                                          isRunningTests: true, userLibrary: userLibrary))
        guard case .test(let chosen) = library else { return XCTFail("Chose \(library)") }
        XCTAssertEqual(chosen.id, id)
    }

    #if DEBUG
    func testTheQALibraryIsNeverTheUsersLibrary() throws {
        // Only the path: nothing in it is opened or read.
        let userLibrary = try CaptureLibrary.userLibraryDirectory()
        XCTAssertTrue(userLibrary.path.hasSuffix("/Application Support/Keeptide/Library"))

        let library = try XCTUnwrap(CaptureLibrary.choose(testSessionID: nil, manualPasteQA: true,
                                                          userLibrary: userLibrary))

        XCTAssertTrue(library.directory.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertFalse(library.directory.path.hasPrefix(userLibrary.deletingLastPathComponent().path))
    }

    func testTheManualPasteQASessionSaysItKeepsNoCopies() async throws {
        let qa = ManualPasteQASession(id: UUID())
        addTeardownBlock { qa.remove() }
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let suiteName = "CaptureSessionTests.qaCapture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let clipboard = SessionClipboard()
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), pasteboard: board,
                                     clipboardReader: clipboard)
        await session.open(manualPasteQA: qa)

        // It keeps no copies, and says so wherever Keeptide says why, so that it is never taken for the user's own.
        XCTAssertTrue(session.isReady)
        XCTAssertEqual(session.captureNotice, "Manual paste QA — new copies are not kept")
        // A copy made while it is open is never even read, over a few rounds of sampling: only its six clips are there.
        clipboard.changeCount += 1
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(clipboard.readsStarted, 0)
        XCTAssertEqual(session.recent.count, 6)
        await session.shutdown()
    }

    func testTheManualPasteQASessionSaysSoInTheMenuAndKeepsNoCopies() async throws {
        let qa = ManualPasteQASession(id: UUID())
        addTeardownBlock { qa.remove() }
        // Opened as the QA library directly, never chosen from launch flags, on a clipboard of the test's own: the QA
        // session the app opens uses the general one.
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let session = CaptureSession(pasteboard: board)
        await session.open(manualPasteQA: qa)
        let configuration = try makeIsolatedSession()
        let keeping = CaptureSession()
        await keeping.initialize(testSessionID: configuration.id)

        // The status menu as the app builds it, as it opens.
        let underXCTest = ["XCTestConfigurationFilePath": "/synthetic/test.xctestconfiguration"]
        func openedMenu(for session: CaptureSession) throws -> NSMenu {
            let bar = AppDelegate.makeMenuBarController(environment: AppEnvironment(captureSession: session),
                launchConfiguration: LaunchConfiguration(arguments: [], environment: underXCTest),
                canRequestQuit: { true })
            let menu = try XCTUnwrap(bar.menu)
            bar.menuWillOpen(menu)
            return menu
        }
        func item(_ identifier: String, in menu: NSMenu) throws -> NSMenuItem {
            try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == identifier })
        }
        let qaMenu = try openedMenu(for: session)
        let keepingMenu = try openedMenu(for: keeping)

        // Only the six harmless clips, and the menu says this is the QA session, which keeps no copies.
        XCTAssertTrue(session.isReady)
        XCTAssertEqual(session.recent.count, 6)
        let qaNotice = try item("CaptureStatusMenuItem", in: qaMenu)
        XCTAssertEqual(qaNotice.title, "Manual paste QA — new copies are not kept")
        XCTAssertFalse(qaNotice.isHidden)
        XCTAssertFalse(qaNotice.isEnabled)
        // A session that keeps new copies says nothing about them.
        XCTAssertTrue(try item("CaptureStatusMenuItem", in: keepingMenu).isHidden)
        // The QA session copies to the clipboard it was given, the test's own.
        let before = board.changeCount
        let newest = try XCTUnwrap(session.recent.first?.history)
        let workspace = try XCTUnwrap(session.libraryWorkspace)
        await workspace.open(newest)
        _ = await workspace.copyCurrent()
        XCTAssertGreaterThan(board.changeCount, before)
        XCTAssertNotNil(board.string(forType: .string))

        await session.shutdown()
        await keeping.shutdown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: qa.directory.path))
    }

    func testManualPasteQASessionRemovesItsLibraryAndPreferences() throws {
        let qa = ManualPasteQASession(id: UUID())
        let other = ManualPasteQASession(id: UUID())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: qa.preferencesSuite))
        let otherDefaults = try XCTUnwrap(UserDefaults(suiteName: other.preferencesSuite))
        addTeardownBlock {
            for session in [qa, other] where FileManager.default.fileExists(atPath: session.directory.path) {
                try FileManager.default.removeItem(at: session.directory)
            }
            defaults.removePersistentDomain(forName: qa.preferencesSuite)
            otherDefaults.removePersistentDomain(forName: other.preferencesSuite)
        }
        // Each session's library is a throwaway folder of its own, never the user's.
        XCTAssertTrue(qa.directory.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertNotEqual(qa.directory, other.directory)
        XCTAssertNotEqual(qa.preferencesSuite, other.preferencesSuite)
        for (session, sessionDefaults) in [(qa, defaults), (other, otherDefaults)] {
            try FileManager.default.createDirectory(at: session.directory, withIntermediateDirectories: true)
            let marker = session.directory.appendingPathComponent("marker")
            XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: Data("qa".utf8)))
            sessionDefaults.set(["com.example.marker"], forKey: "captureExcludedApplications")
        }

        qa.remove()

        XCTAssertFalse(FileManager.default.fileExists(atPath: qa.directory.path))
        XCTAssertTrue(defaults.persistentDomain(forName: qa.preferencesSuite)?.isEmpty ?? true)
        // Another session's library and preferences stay.
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.directory.appendingPathComponent("marker").path))
        XCTAssertEqual(otherDefaults.stringArray(forKey: "captureExcludedApplications"), ["com.example.marker"])
    }

    #endif

    private func makeIsolatedSession() throws -> CaptureTestConfiguration {
        let configuration = CaptureTestConfiguration(id: UUID())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: configuration.directory.path) {
                try FileManager.default.removeItem(at: configuration.directory)
            }
            defaults.removePersistentDomain(forName: configuration.preferencesSuite)
            NSPasteboard(name: .init(configuration.pasteboardName)).releaseGlobally()
        }
        return configuration
    }

    private func lastSearchPage(_ service: SearchService, _ query: String) async throws -> SearchPage {
        var last: SearchPage?
        for try await page in service.search(SearchRequest(query: query, generation: 1)) { last = page }
        return try XCTUnwrap(last)
    }

    func testMissingLocalStateKeepsATestSessionInRecoveryAndSaysWhy() async throws {
        let configuration = CaptureTestConfiguration(id: UUID())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        defaults.set(["com.example.marker"], forKey: "captureExcludedApplications")
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: configuration.directory.path) {
                try FileManager.default.removeItem(at: configuration.directory)
            }
            defaults.removePersistentDomain(forName: configuration.preferencesSuite)
            NSPasteboard(name: .init(configuration.pasteboardName)).releaseGlobally()
        }

        let store = try PersistenceController(directory: configuration.directory)
        let capture = try ContentStoreFixtures.capture([[
            ("public.utf8-plain-text", Data("content survives local loss".utf8)),
        ]])
        try await ContentStoreFixtures.insert(ContentStoreFixtures.item(capture), capture, into: store)
        try await store.close()
        try removeLocalStoreFiles(in: configuration.directory)

        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id)

        XCTAssertFalse(session.isReady)
        XCTAssertEqual(session.captureNotice, "The library requires recovery before it can keep new copies.")

        await session.shutdown()
        let cleanup = CaptureSession()
        await cleanup.initialize(testSessionID: configuration.id, cleanupTestSession: true)
        XCTAssertEqual(cleanup.captureNotice, "Test session removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configuration.directory.path))
        XCTAssertTrue(defaults.persistentDomain(forName: configuration.preferencesSuite)?.isEmpty ?? true)
    }

    func testCleanupInitializationRemovesOnlyItsSyntheticSessionAndKeepsNoCopies() async throws {
        let target = CaptureTestConfiguration(id: UUID())
        let sibling = CaptureTestConfiguration(id: UUID())
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: target.preferencesSuite))
        let siblingDefaults = try XCTUnwrap(UserDefaults(suiteName: sibling.preferencesSuite))
        targetDefaults.set(["com.example.target"], forKey: "captureExcludedApplications")
        siblingDefaults.set(["com.example.sibling"], forKey: "captureExcludedApplications")
        try FileManager.default.createDirectory(at: target.directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling.directory, withIntermediateDirectories: true)
        let targetMarker = target.directory.appendingPathComponent("target-marker")
        let siblingMarker = sibling.directory.appendingPathComponent("sibling-marker")
        XCTAssertTrue(FileManager.default.createFile(atPath: targetMarker.path, contents: Data("target".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: siblingMarker.path, contents: Data("sibling".utf8)))
        let targetBoard = NSPasteboard(name: .init(target.pasteboardName))
        let siblingBoard = NSPasteboard(name: .init(sibling.pasteboardName))
        targetBoard.clearContents()
        siblingBoard.clearContents()
        XCTAssertTrue(targetBoard.setString("target", forType: .string))
        XCTAssertTrue(siblingBoard.setString("sibling", forType: .string))
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: target.directory.path) {
                try FileManager.default.removeItem(at: target.directory)
            }
            if FileManager.default.fileExists(atPath: sibling.directory.path) {
                try FileManager.default.removeItem(at: sibling.directory)
            }
            targetDefaults.removePersistentDomain(forName: target.preferencesSuite)
            siblingDefaults.removePersistentDomain(forName: sibling.preferencesSuite)
            targetBoard.releaseGlobally()
            siblingBoard.releaseGlobally()
        }

        let cleanup = CaptureSession()
        await cleanup.initialize(testSessionID: target.id, cleanupTestSession: true)

        XCTAssertEqual(cleanup.captureNotice, "Test session removed")
        XCTAssertFalse(cleanup.isReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.directory.path))
        XCTAssertTrue(targetDefaults.persistentDomain(forName: target.preferencesSuite)?.isEmpty ?? true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingMarker.path))
        XCTAssertEqual(siblingDefaults.stringArray(forKey: "captureExcludedApplications"), ["com.example.sibling"])
        XCTAssertEqual(siblingBoard.string(forType: .string), "sibling")
    }

    func testQuickAccessIsToldNothingWhileNewCopiesAreKept() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)

        // Before the library opens there is nothing to say: Keeptide keeps new copies as it opens.
        XCTAssertNil(session.captureNotice)
        await session.initialize(testSessionID: configuration.id)
        XCTAssertTrue(session.isReady)
        XCTAssertNil(session.captureNotice)
        // A new copy is kept, and there is still nothing to say.
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        XCTAssertNil(session.captureNotice)
        await session.shutdown()
        XCTAssertNil(session.captureNotice)
    }

    func testALibraryThatCannotOpenSaysWhy() async throws {
        let configuration = try makeIsolatedSession()
        // A file where the library's folder goes: the library cannot open, nor keep new copies.
        try FileManager.default.createDirectory(at: configuration.directory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: configuration.directory.path, contents: Data()))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults))
        await session.initialize(testSessionID: configuration.id)

        XCTAssertFalse(session.isReady)
        XCTAssertEqual(session.captureNotice, "The local library could not be opened.")
    }

    func testALibraryThatStopsWorkingSaysWhyUntilKeeptideReopens() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        await session.initialize(testSessionID: configuration.id)
        XCTAssertTrue(session.isReady)

        // A copy fails in a way the monitor takes for the library's: the library is unavailable until Keeptide
        // reopens, and the session says why.
        clipboard.failure = LibraryStoppedWorking()
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { !session.isReady }
        let reason = "The local library is unavailable. Reopen Keeptide to retry."
        XCTAssertEqual(session.captureNotice, reason)
        // Later copies are not even read, and the reason stays.
        clipboard.failure = nil
        clipboard.changeCount += 1
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(clipboard.readsStarted, 1)
        XCTAssertEqual(session.captureNotice, reason)
        await session.shutdown()
    }

    func testAClipboardTheSystemDeniesSaysWhyUntilANewCopyCanBeRead() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        clipboard.deniesAccess = true
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        await session.initialize(testSessionID: configuration.id)

        // A copy the system does not let Keeptide read: the session says why, and the library stays open.
        clipboard.changeCount += 1
        let reason = "Clipboard access is denied. Allow Keeptide in System Settings to keep new copies."
        try await SearchTestSupport.waitUntil { session.captureNotice == reason }
        XCTAssertTrue(session.isReady)
        // Still denied, the next copy is tried, and the session still says why.
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { clipboard.readsStarted == 2 }
        XCTAssertEqual(session.captureNotice, reason)
        // Allowed meanwhile, the next copy is kept without anything turned back on, and there is nothing to say.
        clipboard.deniesAccess = false
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        XCTAssertEqual(session.recent.first?.title, "Synthetic copy 3")
        XCTAssertNil(session.captureNotice)
        await session.shutdown()
    }

    func testAFullDiskSaysWhyClearsTheSearchCacheAndTriesEachNewCopy() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        clipboard.failure = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteOutOfSpace.rawValue)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        await session.initialize(testSessionID: configuration.id)

        // A copy that finds the disk full: the session says why, and the rebuildable search cache is cleared.
        clipboard.changeCount += 1
        let reason = "Storage is full. Free some space to keep new copies."
        try await SearchTestSupport.waitUntil { session.captureNotice == reason }
        let index = configuration.directory.appendingPathComponent("Search/\(SQLiteSearchIndex.fileName)")
        try await SearchTestSupport.waitUntil { !FileManager.default.fileExists(atPath: index.path) }
        XCTAssertTrue(session.isReady)
        // The next copy is tried as it comes, and still finds the disk full.
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { clipboard.readsStarted == 2 }
        XCTAssertEqual(session.captureNotice, reason)
        // Once there is room, the next copy is kept, and there is nothing to say.
        clipboard.failure = nil
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { session.recent.count == 1 }
        XCTAssertNil(session.captureNotice)
        await session.shutdown()
    }

    func testShuttingDownWhileACopyIsReadKeepsNothingAndSaysNothing() async throws {
        let configuration = try makeIsolatedSession()
        let clipboard = SessionClipboard()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: configuration.preferencesSuite))
        let session = CaptureSession(preferences: CapturePreferences(defaults: defaults), clipboardReader: clipboard)
        await session.initialize(testSessionID: configuration.id)

        // Keeptide quits while a copy is still being read: the shutdown waits for the read, which keeps nothing.
        clipboard.holdsReads = true
        clipboard.changeCount += 1
        try await SearchTestSupport.waitUntil { clipboard.readsStarted == 1 }
        var closed = false
        let shutdown = Task { await session.shutdown(); closed = true }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(closed)
        clipboard.finishHeldReads()
        await shutdown.value
        XCTAssertNil(session.captureNotice)
        let store = try PersistenceController(directory: configuration.directory)
        let rows = try await ContentRepository(controller: store).recent(limit: 10)
        try await store.close()
        XCTAssertTrue(rows.isEmpty)
    }

    private func removeLocalStoreFiles(in directory: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            let url = directory.appendingPathComponent("Local.sqlite" + suffix)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}

/// An error the capture monitor knows nothing of, which it takes for the library's.
private struct LibraryStoppedWorking: Error {}

/// The clipboard a session's monitor reads in place of its named pasteboard, where a copy is a change of count and
/// holds the synthetic text "Synthetic copy <count>". It can refuse every read, as the system does when it denies
/// Keeptide the clipboard, fail every read with `failure`, or hold reads until the test ends them. The panel's tests in
/// `AppLaunchTests` use it too.
@MainActor
final class SessionClipboard: SnapshotReading {
    var changeCount = 0
    var deniesAccess = false
    var failure: (any Error)?
    var holdsReads = false
    /// What the next copies hold, oldest first. Once they run out, each copy is a line of text.
    var copies: [[CapturedRepresentation]] = []
    private(set) var readsStarted = 0
    private var heldReads: [CheckedContinuation<Void, Never>] = []

    func readAsynchronously(sourceApp: String?, expectedChangeCount: Int) async throws -> CaptureSnapshotValue {
        readsStarted += 1
        if deniesAccess { throw SnapshotReaderError.permissionDenied }
        if let failure { throw failure }
        if holdsReads { await withCheckedContinuation { heldReads.append($0) } }
        let text = CapturedRepresentation(typeIdentifier: "public.utf8-plain-text",
                                          bytes: Data("Synthetic copy \(expectedChangeCount)".utf8))
        let representations = copies.isEmpty ? [text] : copies.removeFirst()
        return CaptureSnapshotValue(items: [CapturedPasteboardItem(representations: representations)],
                                    changeCount: expectedChangeCount, sourceApp: sourceApp)
    }

    func finishHeldReads() {
        heldReads.forEach { $0.resume() }
        heldReads = []
    }
}

@MainActor
private final class CallCounter {
    var count = 0
}
