import AppKit
import XCTest
@testable import Keeptide

@MainActor
final class PasteQueueSessionTests: XCTestCase {
    private let identity = StoreIdentity(
        storeID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        generation: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    )

    func testFIFOAndLIFOKeepNextEntryAtTopAndDragWritesVisibleOrder() {
        let queue = makeQueue()
        let entries = (0..<3).map { entry(byte: UInt8($0)) }
        entries.forEach(queue.enqueue)

        XCTAssertEqual(queue.visibleEntries.map(\.id), entries.map(\.id))
        queue.order = .lastInFirstOut
        XCTAssertEqual(queue.visibleEntries.map(\.id), entries.reversed().map(\.id))

        queue.moveVisibleEntry(from: 2, to: 0)
        XCTAssertEqual(queue.visibleEntries.map(\.id), [entries[0].id, entries[2].id, entries[1].id])
        queue.order = .firstInFirstOut
        XCTAssertEqual(queue.visibleEntries.map(\.id), [entries[1].id, entries[2].id, entries[0].id])
    }

    func testMiddleEntrySuccessRemovesOnlyThatEntryAndUndoUsesNeighbourAnchors() {
        let queue = makeQueue()
        let entries = (0..<3).map { entry(byte: UInt8($0)) }
        entries.forEach(queue.enqueue)
        let use = queue.beginUse(entryID: entries[1].id, action: .paste, target: nil)
        queue.finish(useID: try! XCTUnwrap(use).id, outcome: .copied)

        XCTAssertEqual(queue.entries.map(\.id), [entries[0].id, entries[2].id])
        queue.undoLastRemoval()
        XCTAssertEqual(queue.entries.map(\.id), entries.map(\.id))
    }

    func testStaleUseCannotRemoveASecondEntry() {
        let queue = makeQueue()
        let first = entry(byte: 1), second = entry(byte: 2)
        queue.enqueue(first); queue.enqueue(second)
        let use = queue.beginUse(entryID: first.id, action: .paste, target: nil)!
        queue.finish(useID: use.id, outcome: .copied)
        queue.finish(useID: use.id, outcome: .copied)
        XCTAssertEqual(queue.entries.map(\.id), [second.id])
    }

    func testCopiedInsteadKeepsEntryPausedUntilExplicitManualConfirmation() {
        let queue = makeQueue()
        let value = entry(byte: 1)
        queue.enqueue(value)
        let use = queue.beginUse(entryID: value.id, action: .paste, target: nil)!
        queue.finish(useID: use.id, outcome: .copiedInstead(.targetChanged))
        XCTAssertEqual(queue.entries.map(\.id), [value.id])
        XCTAssertEqual(queue.phase, .paused(.copiedInstead(.targetChanged), entryID: value.id))

        queue.confirmManuallyPasted(entryID: value.id)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testCaptureGenerationRejectsAnObservationStartedBeforePause() {
        let queue = makeQueue()
        let old = queue.startCollecting()
        queue.pauseCollecting()
        let current = queue.startCollecting()
        XCTAssertFalse(queue.acceptsCapture(observationGeneration: old))
        XCTAssertTrue(queue.acceptsCapture(observationGeneration: current))
    }

    func testStopInvalidatesUseAndCaptureGeneration() {
        let queue = makeQueue()
        let value = entry(byte: 1)
        let collection = queue.startCollecting()
        queue.enqueue(value)
        let use = queue.beginUse(entryID: value.id, action: .paste, target: nil)!
        queue.stopAndClear()
        queue.finish(useID: use.id, outcome: .copied)
        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.acceptsCapture(observationGeneration: collection))
    }

    func testActiveEntryCannotBeRemovedMovedOrCleared() {
        let queue = makeQueue()
        let first = entry(byte: 1), second = entry(byte: 2)
        queue.enqueue(first)
        queue.enqueue(second)
        let use = queue.beginUse(entryID: first.id, action: .paste, target: nil)!

        XCTAssertFalse(queue.remove(entryID: first.id))
        queue.moveVisibleEntry(from: 0, to: 2)
        queue.clear()

        XCTAssertEqual(queue.entries.map(\.id), [first.id, second.id])
        XCTAssertTrue(queue.accepts(useID: use.id))
    }

    func testClearCanBeUndoneAndRefusedEntryCannotBeMarkedManuallyPasted() {
        let queue = makeQueue()
        let first = entry(byte: 1), second = entry(byte: 2)
        queue.enqueue(first)
        queue.enqueue(second)
        queue.clear()
        queue.undoLastRemoval()
        XCTAssertEqual(queue.entries.map(\.id), [first.id, second.id])
        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertFalse(queue.canTakeNext)
        queue.resume()
        XCTAssertTrue(queue.canTakeNext)

        let use = queue.beginUse(entryID: first.id, action: .paste, target: nil)!
        queue.finish(useID: use.id, outcome: .refused(.stale))
        queue.confirmManuallyPasted(entryID: first.id)
        XCTAssertEqual(queue.entries.map(\.id), [first.id, second.id])
        XCTAssertTrue(queue.remove(entryID: first.id))
        XCTAssertEqual(queue.entries.map(\.id), [second.id])
        XCTAssertEqual(queue.phase, .active)
    }

    func testStopDuringPasteReadEndsSessionBeforeClipboardWrite() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("queued".utf8))]])
        let identity = try await fixture.controller.identity()
        let repository = ContentRepository(controller: fixture.controller)
        let gate = PasteReadGate()
        let started = expectation(description: "queue read started")
        let paste = fixture.service(system: .unavailable, read: { ref in
            started.fulfill()
            await gate.wait()
            return try await repository.read(ref)
        })
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: paste)
        let queued = PasteQueueEntry(storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual)
        queue.enqueue(queued)
        let changeCount = fixture.board.changeCount

        let pending = Task {
            await coordinator.take(entryID: queued.id, action: .copy, target: nil)
        }
        await fulfillment(of: [started], timeout: 3)
        queue.stopAndClear()
        await gate.open()
        await pending.value

        XCTAssertEqual(fixture.board.changeCount, changeCount)
        XCTAssertNil(fixture.board.string(forType: .string))
        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertTrue(queue.entries.isEmpty)
    }

    func testExplicitFinderTargetCopiesWithoutSendingPasteKeys() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("queued".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .finder
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system))
        let queued = PasteQueueEntry(storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual)
        queue.enqueue(queued)

        await coordinator.take(entryID: queued.id, action: .paste, target: .finder)

        XCTAssertEqual(fixture.board.string(forType: .string), "queued")
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(queue.entries.map(\.id), [queued.id])
        guard case .paused(.copiedInstead(.noTarget), let entryID) = queue.phase else {
            return XCTFail("Finder must use the normal copy fallback and keep the queue item")
        }
        XCTAssertEqual(entryID, queued.id)
    }

    func testCancellingTerminalReviewKeepsEntryAndWritesNothing() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("echo one\necho two".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system))
        let queued = PasteQueueEntry(storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual)
        queue.enqueue(queued)
        var reviewUseID: UUID?
        coordinator.onCommandReview = { useID, _ in reviewUseID = useID }
        let changeCount = fixture.board.changeCount

        await coordinator.take(entryID: queued.id, action: .paste, target: .terminal)
        let useID = try XCTUnwrap(reviewUseID)
        coordinator.cancelCommand(useID: useID)

        XCTAssertEqual(fixture.board.changeCount, changeCount)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(queue.entries.map(\.id), [queued.id])
        XCTAssertEqual(queue.phase, .active)
    }

    func testTerminalQueuePasteKeepsEntryWhenReturnStateIsUnknownOrHeld() async throws {
        for held in [nil, true] as [Bool?] {
            let fixture = try PasteFixture(self)
            let ref = try await fixture.insert([[("public.utf8-plain-text", Data("echo queued".utf8))]])
            let identity = try await fixture.controller.identity()
            let fake = FakeDirectPasteSystem()
            fake.front = .terminal
            let queue = PasteQueueSession(storeIdentity: identity)
            let coordinator = PasteQueueCoordinator(
                queue: queue, paste: fixture.service(system: fake.system), returnIsDown: { held }
            )
            let queued = PasteQueueEntry(
                storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual
            )
            queue.enqueue(queued)

            await coordinator.take(entryID: queued.id, action: .paste, target: .terminal)

            XCTAssertNotNil(fixture.board.string(forType: .string))
            XCTAssertEqual(fake.sent, [], "Return state \(String(describing: held)) must not send Command-V")
            XCTAssertEqual(queue.entries.map(\.id), [queued.id])
            XCTAssertEqual(queue.phase, .paused(.copiedInstead(.returnHeld), entryID: queued.id))
        }
    }

    func testTerminalQueuePasteDispatchesAndRemovesEntryOnlyWhenReturnIsKnownUp() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("echo safe".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(
            queue: queue, paste: fixture.service(system: fake.system), returnIsDown: { false }
        )
        let queued = PasteQueueEntry(storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual)
        queue.enqueue(queued)

        await coordinator.take(entryID: queued.id, action: .paste, target: .terminal)

        XCTAssertEqual(fake.sent, [9])
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testQueuePasteDismissesItsPanelBeforePostingCommandV() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("queued".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system))
        let queued = PasteQueueEntry(storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual)
        queue.enqueue(queued)
        var panelWasDismissed = false
        var dismissedBeforeSend = false
        fake.onSend = { dismissedBeforeSend = panelWasDismissed }

        await coordinator.take(
            entryID: queued.id, action: .paste, target: .textEdit,
            dismiss: { panelWasDismissed = true }
        )

        XCTAssertTrue(panelWasDismissed)
        XCTAssertTrue(dismissedBeforeSend)
        XCTAssertEqual(fake.sent, [9])
        XCTAssertTrue(queue.entries.isEmpty)
    }

    func testQueuePanelReturnsWithoutTakingFocusWhileItemsRemainThenStaysHiddenAfterTheLast() async throws {
        let fixture = try PasteFixture(self)
        let firstRef = try await fixture.insert([[("public.utf8-plain-text", Data("first".utf8))]])
        let secondRef = try await fixture.insert([[("public.utf8-plain-text", Data("second".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        let queue = PasteQueueSession(storeIdentity: identity)
        let first = PasteQueueEntry(
            storeIdentity: identity, ref: firstRef, expectedKind: .text, displayTitle: "First", source: .manual
        )
        let second = PasteQueueEntry(
            storeIdentity: identity, ref: secondRef, expectedKind: .text, displayTitle: "Second", source: .manual
        )
        queue.enqueue(first)
        queue.enqueue(second)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        panel.show()
        XCTAssertEqual(panel.window?.isVisible, true)

        try queueButton(labelPrefix: "First", in: panel).performClick(nil)
        try await SearchTestSupport.waitUntil { fake.sent.count == 1 }
        XCTAssertEqual(queue.entries.map(\.id), [second.id])
        XCTAssertEqual(panel.window?.isVisible, true, "The same nonactivating queue panel should return for the rest")

        try queueButton(labelPrefix: "Second", in: panel).performClick(nil)
        try await SearchTestSupport.waitUntil { fake.sent.count == 2 }
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(panel.window?.isVisible, false, "The panel may stay hidden once the final item succeeds")
    }

    func testQueuePanelDoesNotReappearAfterItWasClosedDuringDelivery() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("delayed".utf8))]])
        let identity = try await fixture.controller.identity()
        let repository = ContentRepository(controller: fixture.controller)
        let gate = PasteReadGate()
        let started = expectation(description: "queue panel read started")
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system, read: { ref in
            started.fulfill()
            await gate.wait()
            return try await repository.read(ref)
        })
        let queue = PasteQueueSession(storeIdentity: identity)
        let entry = PasteQueueEntry(
            storeIdentity: identity, ref: ref, expectedKind: .text, displayTitle: "Delayed", source: .manual
        )
        queue.enqueue(entry)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: paste)
        let panel = PasteQueuePanelController(coordinator: coordinator)
        panel.show()

        try queueButton(labelPrefix: "Delayed", in: panel).performClick(nil)
        await fulfillment(of: [started], timeout: 3)
        panel.close()
        await gate.open()
        try await SearchTestSupport.waitUntil { fake.sent.count == 1 }

        XCTAssertEqual(panel.window?.isVisible, false)
        XCTAssertTrue(queue.entries.isEmpty)
    }

    func testQueuePanelAddOpensThePickerWithExplicitInstructions() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        var addRequests = 0
        let panel = PasteQueuePanelController(coordinator: coordinator) { addRequests += 1 }
        addTeardownBlock { panel.close() }
        panel.show()
        let content = try XCTUnwrap(panel.window?.contentView)
        let add = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "PasteQueueAddItem"
        })

        add.performClick(nil)

        XCTAssertEqual(addRequests, 1)
        let status = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSTextField }.first {
            $0.accessibilityIdentifier() == "PasteQueueStatus"
        })
        XCTAssertEqual(
            status.accessibilityValue(),
            WorkflowText.value(
                "Choose an item, then add it to the queue",
                "选择内容后，使用“加入粘贴队列”"
            )
        )
    }

    func testQueuePanelKeepsLongRowsScrollableAndMovesSecondaryActionsIntoItsMenu() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity)
        let longTitle = String(repeating: "A long queue title that must not squeeze actions ", count: 5)
        for index in 0..<12 {
            queue.enqueue(PasteQueueEntry(
                storeIdentity: identity,
                ref: ContentRef(
                    itemID: ItemID(), facet: .history, version: ContentVersion(), digest: Data([UInt8(index)])
                ),
                expectedKind: .text,
                displayTitle: index == 0 ? longTitle : "Queue item \(index + 1)",
                source: .manual
            ))
        }
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        let window = try XCTUnwrap(panel.window)
        let content = try XCTUnwrap(window.contentView)

        content.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSScrollView }.first {
            $0.accessibilityIdentifier() == "PasteQueueEntries"
        })
        scroll.layoutSubtreeIfNeeded()
        content.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(scroll.documentView as? NSStackView)
        let firstRow = try XCTUnwrap(document.arrangedSubviews.first)
        let visibleRect = scroll.documentVisibleRect
        let rowRect = firstRow.convert(firstRow.bounds, to: document)

        XCTAssertFalse(window.isVisible, "Layout must not require presenting or focusing the queue panel")
        XCTAssertGreaterThan(scroll.contentView.bounds.width, 280)
        XCTAssertEqual(document.frame.width, scroll.contentView.bounds.width, accuracy: 1)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height, "Many rows must scroll vertically")
        XCTAssertTrue(visibleRect.intersects(rowRect), "The first queue row must start inside the visible viewport")

        let buttons = allViews(in: firstRow).compactMap { $0 as? NSButton }
        let paste = try XCTUnwrap(buttons.first { ($0.accessibilityLabel() ?? "").hasPrefix(longTitle + ",") })
        XCTAssertEqual(buttons.count, 1, "Copy, remove and ordering controls belong in menus, not every row")
        XCTAssertGreaterThanOrEqual(paste.frame.width, 280)
        XCTAssertGreaterThanOrEqual(paste.frame.height, 52)
        for row in document.arrangedSubviews.prefix(2) {
            let kindIcon = try XCTUnwrap(row.subviews.compactMap { $0 as? NSImageView }.first)
            XCTAssertEqual(row.bounds.maxX - kindIcon.frame.maxX, 10, accuracy: 1,
                           "Short and long titles must keep the type icon aligned at the trailing edge.")
        }

        let next = try XCTUnwrap(allViews(in: content).first {
            $0.accessibilityIdentifier() == "PasteQueueNext"
        })
        let count = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSTextField }.first {
            $0.accessibilityIdentifier() == "PasteQueueCount"
        })
        let more = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "PasteQueueMore"
        })
        XCTAssertFalse(next.isHidden)
        XCTAssertTrue(count.stringValue.hasPrefix("12"))
        XCTAssertGreaterThanOrEqual(more.menu?.items.count ?? 0, 5)
    }

    func testQueuePanelTitleDragHandleWinsTheNativeWindowHitTest() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        let window = try XCTUnwrap(panel.window)
        let content = try XCTUnwrap(window.contentView)
        panel.show()
        content.layoutSubtreeIfNeeded()

        let handle = try XCTUnwrap(allViews(in: content).first {
            $0.accessibilityIdentifier() == "PasteQueueDragHandle"
        })
        let frameView = try XCTUnwrap(content.superview)
        let center = handle.convert(
            NSPoint(x: handle.bounds.midX, y: handle.bounds.midY),
            to: frameView
        )

        XCTAssertTrue(
            frameView.hitTest(center) === handle,
            "The full-size transparent title bar must deliver a real pointer down to the explicit queue drag handle."
        )

        let originalOrigin = window.frame.origin
        try dragQueueWindow(from: handle, in: window, by: NSPoint(x: 18, y: 12))
        XCTAssertEqual(window.frame.origin.x, originalOrigin.x + 18, accuracy: 1)
        XCTAssertEqual(window.frame.origin.y, originalOrigin.y + 12, accuracy: 1)

        window.setFrameOrigin(originalOrigin)
        let title = try XCTUnwrap(allViews(in: content).first {
            $0.accessibilityIdentifier() == "PasteQueueWindowTitle"
        })
        try dragQueueWindow(from: title, in: window, by: NSPoint(x: -18, y: 12))
        XCTAssertEqual(window.frame.origin.x, originalOrigin.x - 18, accuracy: 1)
        XCTAssertEqual(window.frame.origin.y, originalOrigin.y + 12, accuracy: 1)
    }

    func testQueuePanelCopiedInsteadRetainsTheItemUntilTheRecoveryActionConfirmsItWasPasted() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity)
        let queued = entry(byte: 1)
        queue.enqueue(queued)
        let use = try XCTUnwrap(queue.beginUse(entryID: queued.id, action: .paste, target: nil))
        queue.finish(useID: use.id, outcome: .copiedInstead(.targetChanged))
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        let content = try XCTUnwrap(panel.window?.contentView)

        let alert = try XCTUnwrap(allViews(in: content).first {
            $0.accessibilityIdentifier() == "PasteQueueRecoveryAlert"
        })
        let manual = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "PasteQueueManualDone"
        })
        let resume = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "PasteQueueResume"
        })

        XCTAssertFalse(alert.isHidden)
        XCTAssertFalse(manual.isHidden)
        XCTAssertFalse(resume.isHidden)
        XCTAssertEqual(queue.entries.map(\.id), [queued.id])

        manual.performClick(nil)

        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testQueuePanelKeepsItsMovedTopEdgeWhileSizingToContentAndClosingRetainsItems() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity)
        let queued = entry(byte: 1)
        queue.enqueue(queued)
        _ = queue.startCollecting()
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        panel.show()
        let window = try XCTUnwrap(panel.window)
        XCTAssertLessThan(window.frame.height, 320, "One queued item should not leave a large empty panel")
        let movedOrigin = NSPoint(x: 140, y: 180)
        window.setFrameOrigin(movedOrigin)
        let movedTop = window.frame.maxY

        panel.show()

        XCTAssertEqual(window.frame.origin.x, movedOrigin.x, accuracy: 1)
        XCTAssertEqual(window.frame.origin.y, movedOrigin.y, accuracy: 1)

        let second = entry(byte: 2)
        let third = entry(byte: 3)
        queue.enqueue(second)
        queue.enqueue(third)
        try await SearchTestSupport.waitUntil { window.frame.height > 380 }

        XCTAssertEqual(window.frame.minX, movedOrigin.x, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, movedTop, accuracy: 1, "Growing the queue must keep the dragged top edge fixed")

        panel.close()

        XCTAssertFalse(queue.isCollecting)
        XCTAssertEqual(queue.entries.map(\.id), [queued.id, second.id, third.id])
    }

    func testQueuePanelRendersReferenceStatesFromSyntheticQueueData() async throws {
        guard ProcessInfo.processInfo.environment["KEEPTIDE_SNAPSHOT_DIR"] != nil else {
            throw XCTSkip("Set TEST_RUNNER_KEEPTIDE_SNAPSHOT_DIR to render native queue reference states")
        }
        let fixture = try PasteFixture(self)

        func sampleEntry(_ byte: UInt8, _ title: String, _ subtitle: String) -> PasteQueueEntry {
            PasteQueueEntry(
                storeIdentity: identity,
                ref: ContentRef(itemID: ItemID(), facet: .history, version: ContentVersion(), digest: Data([byte])),
                expectedKind: title.contains("链接") ? .url : .text,
                displayTitle: title,
                displaySubtitle: subtitle,
                source: .manual
            )
        }

        let three = PasteQueueSession(storeIdentity: identity)
        _ = three.startCollecting()
        three.enqueue(sampleEntry(1, "周报开头", "各位好，下面是本周产品进展与下周计划。"))
        three.enqueue(sampleEntry(2, "项目链接", "https://example.com/review"))
        three.enqueue(sampleEntry(3, "交付日期", "12 月 18 日（周五）"))
        let threePanel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: three, paste: fixture.service(system: .unavailable))
        )
        try await attachPanelSnapshot(threePanel, named: "Queue-04-Three-Items")

        let two = PasteQueueSession(storeIdentity: identity)
        _ = two.startCollecting()
        two.enqueue(sampleEntry(4, "周报开头", "各位好，下面是本周产品进展与下周计划。"))
        two.enqueue(sampleEntry(5, "交付日期", "12 月 18 日（周五）"))
        let twoPanel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: two, paste: fixture.service(system: .unavailable))
        )
        try await attachPanelSnapshot(twoPanel, named: "Queue-05-Two-Items")

        let empty = PasteQueueSession(storeIdentity: identity)
        _ = empty.startCollecting()
        let emptyPanel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: empty, paste: fixture.service(system: .unavailable))
        )
        try await attachPanelSnapshot(emptyPanel, named: "Queue-06-Empty")

        let paused = PasteQueueSession(storeIdentity: identity)
        let pausedEntry = sampleEntry(6, "周报开头", "各位好，下面是本周产品进展与下周计划。")
        paused.enqueue(pausedEntry)
        let use = try XCTUnwrap(paused.beginUse(entryID: pausedEntry.id, action: .paste, target: nil))
        paused.finish(useID: use.id, outcome: .copiedInstead(.targetChanged))
        let pausedPanel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: paused, paste: fixture.service(system: .unavailable))
        )
        try await attachPanelSnapshot(pausedPanel, named: "Queue-10-Target-Changed")

        let terminalText = "记录周报进度\n准备周五评审"
        let terminalRef = try await fixture.insert([[(("public.utf8-plain-text"), Data(terminalText.utf8))]])
        let terminalIdentity = try await fixture.controller.identity()
        let terminal = PasteQueueSession(storeIdentity: terminalIdentity)
        let terminalEntry = PasteQueueEntry(
            storeIdentity: terminalIdentity,
            ref: terminalRef,
            expectedKind: .text,
            displayTitle: "测试合成内容",
            displaySubtitle: terminalText,
            source: .manual
        )
        terminal.enqueue(terminalEntry)
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let terminalCoordinator = PasteQueueCoordinator(queue: terminal, paste: fixture.service(system: fake.system))
        let terminalPanel = PasteQueuePanelController(coordinator: terminalCoordinator)
        await terminalCoordinator.take(entryID: terminalEntry.id, action: .paste, target: .terminal)
        try await attachPanelSnapshot(terminalPanel, named: "Queue-11-Terminal-Confirmation")

        [threePanel, twoPanel, emptyPanel, pausedPanel, terminalPanel].forEach { $0.close() }
    }

    func testQueuePanelShowsBriefCompletionFeedbackAfterLastSuccessfulPaste() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("final queued item".utf8))]])
        let storeIdentity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .textEdit
        let queue = PasteQueueSession(storeIdentity: storeIdentity)
        let entry = PasteQueueEntry(
            storeIdentity: storeIdentity,
            ref: ref,
            expectedKind: .text,
            displayTitle: "Final item",
            source: .manual
        )
        queue.enqueue(entry)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        panel.show()
        let row = try XCTUnwrap(allViews(in: try XCTUnwrap(panel.window?.contentView)).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier().hasPrefix("PasteQueueEntry-")
        })

        row.performClick(nil)
        try await SearchTestSupport.waitUntil {
            fake.sent.count == 1 && queue.entries.isEmpty && panel.window?.isVisible == false
                && panel.completionFeedbackWindow?.isVisible == true
        }

        let toast = try XCTUnwrap(panel.completionFeedbackWindow)
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        XCTAssertTrue(toast.ignoresMouseEvents)
        XCTAssertEqual(toast.accessibilityLabel(), WorkflowText.value(
            "Queue complete · System ⌘V restored",
            "本次队列已完成 · 已恢复系统 ⌘V"
        ))
        XCTAssertEqual(toast.frame.width, 326, accuracy: 0.5)
        XCTAssertLessThanOrEqual(toast.frame.height, 250)
        let completionViews = allViews(in: try XCTUnwrap(toast.contentView))
        XCTAssertTrue(completionViews.contains {
            $0.accessibilityIdentifier() == "PasteQueueCompletionTitle"
                && $0.accessibilityLabel() == WorkflowText.value("Paste Queue", "粘贴队列")
        })
        XCTAssertTrue(completionViews.contains {
            $0.accessibilityIdentifier() == "PasteQueueCompletionMessage"
                && $0.accessibilityLabel() == WorkflowText.value("Queue complete", "本次队列已完成")
        })
        XCTAssertTrue(completionViews.contains {
            $0.accessibilityIdentifier() == "PasteQueueCompletionDetail"
                && $0.accessibilityLabel() == WorkflowText.value(
                    "No items remain in the queue.",
                    "队列现在为空，可以继续正常粘贴。"
                )
        })
        XCTAssertTrue(completionViews.contains {
            $0.accessibilityIdentifier() == "PasteQueueCompletionSystemPaste"
                && $0.accessibilityLabel() == WorkflowText.value(
                    "Normal system ⌘V restored",
                    "系统普通 ⌘V 已恢复"
                )
        })
        for identifier in ["PasteQueueCompletionMessage", "PasteQueueCompletionDetail"] {
            let view = try XCTUnwrap(completionViews.first {
                $0.accessibilityIdentifier() == identifier
            })
            let frame = view.convert(view.bounds, to: toast.contentView)
            XCTAssertEqual(frame.midX, toast.contentView?.bounds.midX ?? 0, accuracy: 1)
        }
        for identifier in ["PasteQueueCompletionTopSeparator", "PasteQueueCompletionBottomSeparator"] {
            let view = try XCTUnwrap(completionViews.first {
                $0.accessibilityIdentifier() == identifier
            })
            let frame = view.convert(view.bounds, to: toast.contentView)
            XCTAssertEqual(frame.minX, 0, accuracy: 1)
            XCTAssertEqual(frame.maxX, toast.contentView?.bounds.maxX ?? 0, accuracy: 1)
        }
        if ProcessInfo.processInfo.environment["KEEPTIDE_SNAPSHOT_DIR"] != nil {
            let png = try await WorkflowWindowSnapshot.png(of: toast)
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "Queue-06-Completed"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertGreaterThan(png.count, 1_000)
        }
        try await Task.sleep(for: .milliseconds(2_100))
        XCTAssertFalse(toast.isVisible)
    }

    func testConfirmedTerminalCommandStillChecksReturnBeforeSendingOrRemoving() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[(
            "public.utf8-plain-text", Data("echo one\necho two".utf8)
        )]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(
            queue: queue, paste: fixture.service(system: fake.system), returnIsDown: { true }
        )
        let queued = PasteQueueEntry(storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual)
        queue.enqueue(queued)
        var reviewUseID: UUID?
        coordinator.onCommandReview = { useID, _ in reviewUseID = useID }

        await coordinator.take(entryID: queued.id, action: .paste, target: .terminal)
        let useID = try XCTUnwrap(reviewUseID)
        await coordinator.confirmCommand(useID: useID)

        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(queue.entries.map(\.id), [queued.id])
        XCTAssertEqual(queue.phase, .paused(.copiedInstead(.returnHeld), entryID: queued.id))
    }

    func testQueueRejectsKeeptideAsAClickPasteTarget() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("queued".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        let ownTarget = PasteTarget(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleIdentifier: Bundle.main.bundleIdentifier, name: "Keeptide", windowNumber: 99
        )
        fake.front = ownTarget
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system))
        let queued = PasteQueueEntry(storeIdentity: identity, ref: ref, expectedKind: .text, source: .manual)
        queue.enqueue(queued)

        await coordinator.take(entryID: queued.id, action: .paste, target: ownTarget)

        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(queue.entries.map(\.id), [queued.id])
        XCTAssertEqual(queue.phase, .paused(.copiedInstead(.noTarget), entryID: queued.id))
    }

    func testStoppingTemplateUseEndsItsBoundPasteSession() async throws {
        let fixture = try PasteFixture(self)
        let identity = try await fixture.controller.identity()
        let queue = PasteQueueSession(storeIdentity: identity)
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        let queued = PasteQueueEntry(
            storeIdentity: identity,
            ref: ContentRef(itemID: ItemID(), facet: .memo, version: ContentVersion(), digest: Data([1])),
            expectedKind: .text, expectedMemoKind: .promptTemplate, memoFingerprint: Data([2]), source: .manual
        )
        queue.enqueue(queued)
        var templateSession: PasteSession?
        var templateUseID: UUID?
        var stoppedUseID: UUID?
        coordinator.onStopActiveUse = { stoppedUseID = $0 }
        coordinator.useTemplate = { _, use, _ in
            templateUseID = use.id
            templateSession = coordinator.beginTemplateSession(useID: use.id, target: nil)
        }

        await coordinator.take(entryID: queued.id, action: .paste, target: nil)
        XCTAssertEqual(templateSession?.isOpen, true)
        queue.stopAndClear()
        XCTAssertEqual(templateSession?.isOpen, false)
        XCTAssertEqual(stoppedUseID, templateUseID)
    }

    private func makeQueue() -> PasteQueueSession {
        PasteQueueSession(storeIdentity: identity)
    }

    private func entry(byte: UInt8) -> PasteQueueEntry {
        PasteQueueEntry(
            storeIdentity: identity,
            ref: ContentRef(itemID: ItemID(), facet: .history, version: ContentVersion(), digest: Data([byte])),
            expectedKind: .text, source: .manual
        )
    }

    private func queueButton(labelPrefix: String, in controller: PasteQueuePanelController) throws -> NSButton {
        return try XCTUnwrap(allViews(in: try XCTUnwrap(controller.window?.contentView)).compactMap {
            $0 as? NSButton
        }.first {
            ($0.accessibilityLabel() ?? "").hasPrefix(labelPrefix + ",")
        })
    }

    private func attachPanelSnapshot(_ controller: PasteQueuePanelController, named name: String) async throws {
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: .darkAqua)
        controller.show()
        try await Task.sleep(for: .milliseconds(80))
        let png = try await WorkflowWindowSnapshot.png(of: window)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThan(png.count, 4_000)
    }

    private func dragQueueWindow(from view: NSView, in window: NSWindow, by delta: NSPoint) throws {
        let start = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let end = NSPoint(x: start.x + delta.x, y: start.y + delta.y)
        func event(_ type: NSEvent.EventType, at location: NSPoint, number: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: location,
                modifierFlags: [],
                timestamp: TimeInterval(number),
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: number,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
        }
        window.sendEvent(try event(.leftMouseDown, at: start, number: 1))
        window.sendEvent(try event(.leftMouseDragged, at: end, number: 2))
        window.sendEvent(try event(.leftMouseUp, at: end, number: 3))
    }

    private func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }
}
