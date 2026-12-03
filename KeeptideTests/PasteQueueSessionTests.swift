import AppKit
import XCTest
@testable import Keeptide

@MainActor
final class PasteQueueSessionTests: XCTestCase {
    private let identity = StoreIdentity(
        storeID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        generation: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    )

    func testQueueWindowPlacementUsesTheScreenWithMostOverlapIncludingNegativeOrigins() throws {
        let left = NSRect(x: -1_280, y: -180, width: 1_280, height: 800)
        let main = NSRect(x: 0, y: 0, width: 1_440, height: 900)

        XCTAssertEqual(
            QueueWindowPlacement.visibleFrame(
                for: NSRect(x: -1_050, y: 80, width: 326, height: 363),
                among: [main, left]),
            left
        )
        XCTAssertEqual(
            QueueWindowPlacement.visibleFrame(
                for: NSRect(x: -80, y: 80, width: 326, height: 363),
                among: [left, main]),
            main
        )
        XCTAssertEqual(
            QueueWindowPlacement.visibleFrame(
                for: NSRect(x: 2_800, y: 100, width: 326, height: 363),
                among: [left, main]),
            main,
            "A window left behind by a disconnected display should use the nearest remaining screen."
        )
    }

    func testQueueWindowPlacementFitsEveryEdgeInsideTheScreensVisibleFrame() {
        let visible = NSRect(x: -1_280, y: -180, width: 1_280, height: 800)
        let safe = visible.insetBy(dx: QueueWindowPlacement.edgeInset, dy: QueueWindowPlacement.edgeInset)
        for frame in [
            NSRect(x: -1_600, y: 0, width: 326, height: 363),
            NSRect(x: -100, y: 0, width: 326, height: 363),
            NSRect(x: -900, y: -400, width: 326, height: 363),
            NSRect(x: -900, y: 700, width: 326, height: 363),
        ] {
            let fitted = QueueWindowPlacement.fitted(frame, to: visible)
            XCTAssertTrue(safe.contains(fitted), "\(frame) should fit within \(safe), got \(fitted)")
        }
    }

    func testQueueWindowPlacementShrinksThePanelToACompactScreen() {
        let visible = NSRect(x: 0, y: 0, width: 350, height: 520)
        let safe = visible.insetBy(dx: QueueWindowPlacement.edgeInset, dy: QueueWindowPlacement.edgeInset)

        let fitted = QueueWindowPlacement.fitted(
            NSRect(x: -100, y: -100, width: PasteQueuePanelController.regularWidth, height: 600),
            to: visible
        )

        XCTAssertEqual(fitted, safe)
    }

    func testInvisibleQueueRejectsEnqueueAndDoesNotBecomeActive() {
        let queue = PasteQueueSession(storeIdentity: identity)
        let observation = queue.startCollecting()
        queue.enqueue(entry(byte: 1))
        XCTAssertNil(queue.captureObservationGeneration)
        XCTAssertFalse(queue.acceptsRequest(generation: queue.requestGeneration))
        XCTAssertFalse(queue.acceptsCapture(observationGeneration: observation))
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertFalse(queue.canTakeNext)
    }

    func testOrderingTheWindowOutEndsTheQueueBeforeAnotherCopyCanArrive() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity)
        let panel = PasteQueuePanelController(coordinator: PasteQueueCoordinator(
            queue: queue, paste: fixture.service(system: .unavailable)))
        panel.show()
        defer { panel.close() }
        let observation = queue.startCollecting()
        let request = queue.requestGeneration
        queue.enqueue(entry(byte: 1))
        XCTAssertTrue(queue.canTakeNext)

        try XCTUnwrap(panel.window).orderOut(nil)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.isCollecting)
        XCTAssertFalse(queue.acceptsCapture(observationGeneration: observation))
        queue.enqueue(entry(byte: 2))
        XCTAssertTrue(queue.entries.isEmpty)

        panel.show()
        XCTAssertFalse(queue.acceptsRequest(generation: request))
        let fresh = entry(byte: 3)
        queue.enqueue(fresh)
        XCTAssertEqual(queue.visibleEntries, [fresh])
    }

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

    func testEmptyCollectingQueueKeepsItsPendingFirstAddAlive() {
        let queue = makeQueue()
        _ = queue.startCollecting()
        let request = queue.requestGeneration

        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertTrue(queue.isCollecting)
        XCTAssertTrue(queue.acceptsRequest(generation: request))
        XCTAssertEqual(queue.phase, .active)
    }

    func testFreshRequestCanAddTheFirstItemBeforeCollectionStarts() {
        let queue = makeQueue()

        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertTrue(queue.acceptsRequest(generation: queue.requestGeneration))
    }

    func testPendingAddSurvivesEntryChangesUntilTheQueueActuallyEnds() {
        let queue = makeQueue()
        _ = queue.startCollecting()
        let request = queue.requestGeneration
        let first = entry(byte: 1), second = entry(byte: 2)
        queue.enqueue(first)
        queue.enqueue(second)

        XCTAssertTrue(queue.remove(entryID: first.id))
        XCTAssertEqual(queue.entries.map(\.id), [second.id])
        XCTAssertTrue(queue.isCollecting)
        XCTAssertTrue(queue.acceptsRequest(generation: request))

        XCTAssertTrue(queue.remove(entryID: second.id))
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.isCollecting)
        XCTAssertFalse(queue.acceptsRequest(generation: request))
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testClearingQueueStopsCollectionAndInvalidatesPendingAdds() {
        let queue = makeQueue()
        _ = queue.startCollecting()
        queue.enqueue(entry(byte: 1))
        let request = queue.requestGeneration
        let observation = try! XCTUnwrap(queue.captureObservationGeneration)

        queue.clear()

        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.isCollecting)
        XCTAssertFalse(queue.acceptsRequest(generation: request))
        XCTAssertFalse(queue.acceptsCapture(observationGeneration: observation))
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testStopInvalidatesUseAndCaptureGeneration() {
        let queue = makeQueue()
        let value = entry(byte: 1)
        let collection = queue.startCollecting()
        let request = queue.requestGeneration
        queue.enqueue(value)
        let use = queue.beginUse(entryID: value.id, action: .paste, target: nil)!
        queue.stopAndClear()
        queue.finish(useID: use.id, outcome: .copied)
        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.acceptsCapture(observationGeneration: collection))
        XCTAssertFalse(queue.acceptsRequest(generation: request))
    }

    func testSuccessfulUseOnlyEndsCollectionAfterTheLastItem() {
        let queue = makeQueue()
        _ = queue.startCollecting()
        let first = entry(byte: 1), second = entry(byte: 2)
        queue.enqueue(first)
        queue.enqueue(second)
        let request = queue.requestGeneration

        let firstUse = try! XCTUnwrap(queue.beginUse(entryID: first.id, action: .paste, target: nil))
        queue.finish(useID: firstUse.id, outcome: .dispatched(.textEdit))
        XCTAssertEqual(queue.entries.map(\.id), [second.id])
        XCTAssertTrue(queue.isCollecting)
        XCTAssertTrue(queue.acceptsRequest(generation: request))
        XCTAssertEqual(queue.phase, .active)

        let secondUse = try! XCTUnwrap(queue.beginUse(entryID: second.id, action: .paste, target: nil))
        queue.finish(useID: secondUse.id, outcome: .dispatched(.textEdit))
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.isCollecting)
        XCTAssertFalse(queue.acceptsRequest(generation: request))
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testFailedAndCancelledUseKeepEntryCollectionAndPendingAdds() {
        let queue = makeQueue()
        _ = queue.startCollecting()
        let value = entry(byte: 1)
        queue.enqueue(value)
        let request = queue.requestGeneration

        let refused = try! XCTUnwrap(queue.beginUse(entryID: value.id, action: .paste, target: nil))
        queue.finish(useID: refused.id, outcome: .refused(.stale))
        XCTAssertEqual(queue.entries.map(\.id), [value.id])
        XCTAssertTrue(queue.isCollecting)
        XCTAssertTrue(queue.acceptsRequest(generation: request))

        queue.resume()
        let cancelled = try! XCTUnwrap(queue.beginUse(entryID: value.id, action: .paste, target: nil))
        queue.cancel(useID: cancelled.id)
        XCTAssertEqual(queue.entries.map(\.id), [value.id])
        XCTAssertTrue(queue.isCollecting)
        XCTAssertTrue(queue.acceptsRequest(generation: request))
        XCTAssertEqual(queue.phase, .active)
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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

    func testClosingAndReopeningDuringValidationCannotDeliverTheOldUse() async throws {
        let fixture = try PasteFixture(self)
        let oldRef = try await fixture.insert([[(("public.utf8-plain-text"), Data("old".utf8))]])
        let newRef = try await fixture.insert([[(("public.utf8-plain-text"), Data("new".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        let gate = PasteReadGate()
        let started = expectation(description: "queue validation started")
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let coordinator = PasteQueueCoordinator(
            queue: queue,
            paste: fixture.service(system: fake.system),
            validate: { _ in
                started.fulfill()
                await gate.wait()
                return true
            }
        )
        let old = PasteQueueEntry(storeIdentity: identity, ref: oldRef, expectedKind: .text, source: .manual)
        queue.enqueue(old)
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        panel.show()
        let changeCount = fixture.board.changeCount

        let pending = Task {
            await coordinator.take(entryID: old.id, action: .paste, target: .textEdit)
        }
        await fulfillment(of: [started], timeout: 3)
        panel.close()
        let replacement = PasteQueueEntry(
            storeIdentity: identity, ref: newRef, expectedKind: .text, displayTitle: "Replacement", source: .manual
        )
        panel.show()
        queue.enqueue(replacement)
        await gate.open()
        await pending.value

        XCTAssertEqual(fixture.board.changeCount, changeCount)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(queue.entries.map(\.id), [replacement.id])
        XCTAssertEqual(queue.phase, .active)
        XCTAssertEqual(panel.window?.isVisible, true)
    }

    func testExplicitFinderTargetCopiesWithoutSendingPasteKeys() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("queued".utf8))]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .finder
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let window = try XCTUnwrap(panel.window)
        let visible = try XCTUnwrap(
            QueueWindowPlacement.visibleFrame(
                for: window.frame, among: NSScreen.screens.map(\.visibleFrame)))
        fake.onSend = {
            window.setFrameOrigin(NSPoint(x: visible.maxX + 100, y: visible.minY - 100))
        }

        // A row click pastes that exact item, even when it is not next in FIFO order.
        try queueButton(labelPrefix: "Second", in: panel).performClick(nil)
        try await SearchTestSupport.waitUntil { fake.sent.count == 1 }
        XCTAssertEqual(queue.entries.map(\.id), [first.id])
        XCTAssertEqual(panel.window?.isVisible, true, "The same nonactivating queue panel should return for the rest")
        let finalVisible = try XCTUnwrap(
            QueueWindowPlacement.visibleFrame(
                for: window.frame, among: NSScreen.screens.map(\.visibleFrame)))
        XCTAssertTrue(
            finalVisible.insetBy(dx: QueueWindowPlacement.edgeInset, dy: QueueWindowPlacement.edgeInset)
                .contains(window.frame),
            "Returning after a direct paste must not restore the queue off screen."
        )

        try queueButton(labelPrefix: "First", in: panel).performClick(nil)
        try await SearchTestSupport.waitUntil { fake.sent.count == 2 }
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(panel.window?.isVisible, false, "The panel may stay hidden once the final item succeeds")
    }

    func testQueueRowsRequireTwoPressesOnTheSameRowAndKeepTheirAccessibilityAction() async throws {
        let fixture = try PasteFixture(self)
        let firstRef = try await fixture.insert([[("public.utf8-plain-text", Data("first".utf8))]])
        let secondRef = try await fixture.insert([[("public.utf8-plain-text", Data("second".utf8))]])
        let storeIdentity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        let queue = PasteQueueSession(storeIdentity: storeIdentity, isWindowVisible: { true })
        let firstEntry = PasteQueueEntry(
            storeIdentity: storeIdentity, ref: firstRef, expectedKind: .text,
            displayTitle: "First", source: .manual
        )
        let secondEntry = PasteQueueEntry(
            storeIdentity: storeIdentity, ref: secondRef, expectedKind: .text,
            displayTitle: "Second", source: .manual
        )
        queue.enqueue(firstEntry)
        queue.enqueue(secondEntry)
        let panel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system))
        )
        addTeardownBlock { panel.close() }
        panel.show()
        let first = try queueButton(labelPrefix: "First", in: panel)
        let second = try queueButton(labelPrefix: "Second", in: panel)

        try clickQueueRow(first, count: 1, timestamp: 100)
        try clickQueueRow(second, count: 2, timestamp: 100.05)
        await Task.yield()
        XCTAssertEqual(fake.sent, [], "A second press on another row cannot finish the first row's click run.")
        XCTAssertEqual(queue.entries.count, 2)

        try clickQueueRow(first, count: 2, timestamp: 200)
        await Task.yield()
        XCTAssertEqual(fake.sent, [], "A count-two event without a preceding first press cannot activate a row.")
        XCTAssertEqual(queue.entries.count, 2)

        try clickQueueRow(first, count: 3, timestamp: 250)
        await Task.yield()
        XCTAssertEqual(fake.sent, [], "A third press cannot activate a row or carry a click run forward.")
        XCTAssertEqual(queue.entries.count, 2)

        try clickQueueRow(first, count: 1, timestamp: 300)
        try clickQueueRow(first, count: 2, timestamp: 300 + NSEvent.doubleClickInterval / 2)
        try await SearchTestSupport.waitUntil { fake.sent.count == 1 }
        XCTAssertEqual(queue.entries.map(\.id), [secondEntry.id])
        try await SearchTestSupport.waitUntil {
            guard let content = panel.window?.contentView else { return false }
            return allViews(in: content).contains {
                $0.accessibilityIdentifier() == "PasteQueueCount"
                    && $0.toolTip == WorkflowText.value("1 items", "1 项")
            }
        }

        let remaining = try queueButton(labelPrefix: "Second", in: panel)
        remaining.performClick(nil)
        try await SearchTestSupport.waitUntil { fake.sent.count == 2 }
        XCTAssertTrue(queue.entries.isEmpty, "The accessibility press remains an immediate explicit action.")
    }

    func testQueueDeliveryKeepsThePanelVisibleCollapsesAMiddleRowAndCannotReopenAfterClose() async throws {
        let fixture = try PasteFixture(self)
        var refs: [ContentRef] = []
        for text in ["first", "middle", "last"] {
            refs.append(try await fixture.insert([[("public.utf8-plain-text", Data(text.utf8))]]))
        }
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let entries = zip(refs, ["First", "Middle", "Last"]).map { ref, title in
            PasteQueueEntry(
                storeIdentity: identity, ref: ref, expectedKind: .text,
                displayTitle: title, source: .manual
            )
        }
        entries.forEach(queue.enqueue)
        let panel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: fake.system)),
            reducesMotion: { false }
        )
        addTeardownBlock { panel.close() }
        panel.show()
        let window = try XCTUnwrap(panel.window)
        let firstBefore = try queueButton(labelPrefix: "First", in: panel)
        let lastBefore = try queueButton(labelPrefix: "Last", in: panel)
        let initialFrame = window.frame
        var visibleDuringSend: [Bool] = []
        var frameDuringSend: [NSRect] = []
        fake.onSend = {
            visibleDuringSend.append(window.isVisible)
            frameDuringSend.append(window.frame)
        }

        let middle = try queueButton(labelPrefix: "Middle", in: panel)
        try clickQueueRow(middle, count: 1, timestamp: 100)
        try clickQueueRow(middle, count: 2, timestamp: 100 + NSEvent.doubleClickInterval / 2)
        try await SearchTestSupport.waitUntil { fake.sent.count == 1 }

        XCTAssertEqual(visibleDuringSend, [true], "Delivery must not order out and recreate the queue window.")
        XCTAssertEqual(frameDuringSend, [initialFrame], "The row transition starts after the target receives ⌘V.")
        XCTAssertTrue(window.isVisible)
        try await SearchTestSupport.waitUntil(timeout: .milliseconds(160)) {
            guard let opacity = middle.layer?.presentation()?.opacity else { return false }
            return opacity > 0.01 && opacity < 0.99
        }
        try await SearchTestSupport.waitUntil {
            let labels = self.queueRowLabels(in: panel)
            return labels.count == 2 && labels[0].hasPrefix("First,") && labels[1].hasPrefix("Last,")
        }
        XCTAssertEqual(queue.visibleEntries.map(\.id), [entries[0].id, entries[2].id])
        XCTAssertTrue(try queueButton(labelPrefix: "First", in: panel) === firstBefore)
        XCTAssertTrue(try queueButton(labelPrefix: "Last", in: panel) === lastBefore)
        XCTAssertLessThan(window.frame.height, initialFrame.height)

        let last = try queueButton(labelPrefix: "Last", in: panel)
        let lastMenu = try XCTUnwrap(last.menu)
        lastMenu.performActionForItem(at: try XCTUnwrap(lastMenu.items.firstIndex { $0.title == "Paste now" }))
        try await SearchTestSupport.waitUntil { fake.sent.count == 2 }
        panel.close()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(visibleDuringSend, [true, true])
        XCTAssertFalse(window.isVisible, "An animation completion from an earlier delivery must not reopen a closed queue.")
        XCTAssertTrue(queue.entries.isEmpty)
    }

    func testQueuePanelFinishesTwoOverlappingRowRemovalsWithoutRebuildingSurvivors() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let entries = [
            queueEntry(byte: 31, title: "First"),
            queueEntry(byte: 32, title: "Second"),
            queueEntry(byte: 33, title: "Third"),
            queueEntry(byte: 34, title: "Fourth"),
        ]
        entries.forEach(queue.enqueue)
        let panel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable)),
            reducesMotion: { false }
        )
        addTeardownBlock { panel.close() }
        panel.show()
        let window = try XCTUnwrap(panel.window)
        let first = try queueButton(labelPrefix: "First", in: panel)
        let second = try queueButton(labelPrefix: "Second", in: panel)
        let third = try queueButton(labelPrefix: "Third", in: panel)
        let fourth = try queueButton(labelPrefix: "Fourth", in: panel)
        let initialHeight = window.frame.height

        XCTAssertTrue(queue.remove(entryID: entries[1].id))
        try await SearchTestSupport.waitUntil(timeout: .milliseconds(160)) {
            guard let opacity = second.layer?.presentation()?.opacity else { return false }
            return opacity > 0.01 && opacity < 0.99
        }
        XCTAssertTrue(queue.remove(entryID: entries[2].id))

        try await SearchTestSupport.waitUntil {
            let labels = self.queueRowLabels(in: panel)
            return labels.count == 2 && labels[0].hasPrefix("First,") && labels[1].hasPrefix("Fourth,")
        }
        XCTAssertNil(second.superview)
        XCTAssertNil(third.superview)
        XCTAssertTrue(try queueButton(labelPrefix: "First", in: panel) === first)
        XCTAssertTrue(try queueButton(labelPrefix: "Fourth", in: panel) === fourth)
        XCTAssertEqual(queue.visibleEntries.map(\.id), [entries[0].id, entries[3].id])
        XCTAssertTrue(window.isVisible)
        XCTAssertLessThan(window.frame.height, initialHeight)
    }

    func testQueuePanelHonorsReducedMotionWhenRemovingARow() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let entries = [
            queueEntry(byte: 41, title: "First"),
            queueEntry(byte: 42, title: "Second"),
            queueEntry(byte: 43, title: "Third"),
        ]
        entries.forEach(queue.enqueue)
        let panel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable)),
            reducesMotion: { true }
        )
        addTeardownBlock { panel.close() }
        panel.show()
        let removed = try queueButton(labelPrefix: "Second", in: panel)

        XCTAssertTrue(queue.remove(entryID: entries[1].id))

        try await SearchTestSupport.waitUntil {
            let labels = self.queueRowLabels(in: panel)
            return labels.count == 2 && labels[0].hasPrefix("First,") && labels[1].hasPrefix("Third,")
        }
        XCTAssertNil(removed.superview)
        let remaining = [
            try queueButton(labelPrefix: "First", in: panel),
            try queueButton(labelPrefix: "Third", in: panel),
        ]
        XCTAssertTrue(remaining.allSatisfy { $0.layer?.animationKeys()?.isEmpty != false })
        XCTAssertTrue(panel.window?.isVisible == true)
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(panel.window?.isVisible, false)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(fake.sent, [], "Closing the queue must cancel the hidden in-flight delivery")
    }

    func testEmptyCollectingQueuePanelStaysOpenForItsPendingFirstCapture() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        _ = queue.startCollecting()
        let panel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        )
        addTeardownBlock { panel.close() }

        panel.show()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(panel.window?.isVisible, true)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertTrue(queue.isCollecting)

        queue.enqueue(entry(byte: 1))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(panel.window?.isVisible, true)
        XCTAssertEqual(queue.entries.count, 1)
    }

    func testRemovingOrClearingTheLastItemClosesTheQueuePanel() async throws {
        let fixture = try PasteFixture(self)
        for clears in [false, true] {
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
            _ = queue.startCollecting()
            let queued = entry(byte: clears ? 2 : 1)
            queue.enqueue(queued)
            let panel = PasteQueuePanelController(
                coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
            )
            panel.show()

            if clears {
                queue.clear()
            } else {
                XCTAssertTrue(queue.remove(entryID: queued.id))
            }
            try await SearchTestSupport.waitUntil { panel.window?.isVisible == false }

            XCTAssertTrue(queue.entries.isEmpty, clears ? "clear" : "remove")
            XCTAssertFalse(queue.isCollecting, clears ? "clear" : "remove")
            XCTAssertEqual(queue.phase, .inactive, clears ? "clear" : "remove")
            queue.undoLastRemoval()
            XCTAssertTrue(queue.entries.isEmpty, "An ended window cannot restore items into the next queue.")
        }
    }

    func testQueuePanelAddOpensThePickerWithExplicitInstructions() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        var addRequests = 0
        let panel = PasteQueuePanelController(coordinator: coordinator, onAdd: { addRequests += 1 })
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
            status.stringValue,
            WorkflowText.value("Choose an item, then add it to the queue", "选择内容后，使用“加入粘贴队列”")
        )
        XCTAssertEqual(
            status.accessibilityHelp(),
            "In Quick Access, choose a clip, then choose Add to Paste Queue from its actions."
        )
    }

    func testQueuePanelKeepsLongRowsScrollableAndMovesSecondaryActionsIntoItsMenu() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        XCTAssertEqual(window.frame.width, PasteQueuePanelController.regularWidth, accuracy: 0.5)
        XCTAssertEqual(window.maxSize.width, PasteQueuePanelController.maximumWidth, accuracy: 0.5)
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
        XCTAssertTrue(try XCTUnwrap(paste.toolTip).contains("Double-click to paste"))
        XCTAssertGreaterThanOrEqual(paste.frame.width, 280)
        XCTAssertGreaterThanOrEqual(paste.frame.height, 52)
        for row in document.arrangedSubviews.prefix(2) {
            let kindIcon = try XCTUnwrap(row.subviews.compactMap { $0 as? NSImageView }.first)
            XCTAssertEqual(row.bounds.maxX - kindIcon.frame.maxX, 10, accuracy: 1,
                           "Short and long titles must keep the type icon aligned at the trailing edge.")
        }

        XCTAssertFalse(allViews(in: content).contains {
            $0.accessibilityIdentifier() == "PasteQueueNext"
        })
        let count = try XCTUnwrap(allViews(in: content).first {
            $0.accessibilityIdentifier() == "PasteQueueCount"
        })
        let more = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "PasteQueueMore"
        })
        XCTAssertEqual(count.accessibilityLabel(), "12 items in queue")
        XCTAssertGreaterThanOrEqual(more.menu?.items.count ?? 0, 5)
        let status = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSTextField }.first {
            $0.accessibilityIdentifier() == "PasteQueueStatus"
        })
        XCTAssertEqual(
            status.stringValue,
            WorkflowText.value("Double-click any item to paste it directly", "双击任意项可直接粘贴")
        )
        XCTAssertEqual(
            status.accessibilityHelp(),
            "Default Command-V item: \(longTitle). Double-click any row to paste it."
        )
    }

    func testQueuePanelKeepsItsCompactWidthWhenLongContentRefreshesAndTheWindowReopens() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        _ = queue.startCollecting()
        let longTitle =
            "发布前核对沙箱网络默认值、签名结果、数据迁移和回滚路径，确认每一项都已通过"
        queue.enqueue(queueEntry(
            byte: 1,
            title: longTitle
        ))
        let panel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        )
        addTeardownBlock { panel.close() }
        let window = try XCTUnwrap(panel.window)

        panel.show()
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertEqual(window.frame.width, PasteQueuePanelController.regularWidth, accuracy: 0.5)
        XCTAssertLessThanOrEqual(content.bounds.width, PasteQueuePanelController.maximumWidth)
        let row = try queueButton(labelPrefix: longTitle, in: panel)
        let title = try XCTUnwrap(allViews(in: row).compactMap { $0 as? NSTextField }.first {
            $0.stringValue == longTitle
        })
        XCTAssertEqual(title.maximumNumberOfLines, 1)
        XCTAssertEqual(title.lineBreakMode, .byTruncatingTail)
        XCTAssertGreaterThan(title.bounds.width, 0)
        XCTAssertGreaterThan(
            title.intrinsicContentSize.width, title.bounds.width,
            "The natural long title must actually take the single-line tail-truncation path."
        )
        XCTAssertTrue(row.bounds.contains(title.convert(title.bounds, to: row)))
        let kindIcon = try XCTUnwrap(row.subviews.compactMap { $0 as? NSImageView }.first)
        XCTAssertGreaterThan(kindIcon.bounds.width, 0)
        XCTAssertTrue(
            content.bounds.contains(kindIcon.convert(kindIcon.bounds, to: content)),
            "The trailing type icon must remain inside the compact content bounds."
        )
        let end = try XCTUnwrap(allViews(in: content).first {
            $0.accessibilityIdentifier() == "PasteQueueEnd"
        })
        XCTAssertGreaterThan(end.bounds.width, 0)
        XCTAssertTrue(
            content.bounds.contains(end.convert(end.bounds, to: content)),
            "The footer End action must remain inside the compact content bounds."
        )
        try await attachPanelSnapshot(panel, named: "Queue-Compact-Long-Text")

        queue.enqueue(queueEntry(
            byte: 2,
            title: String(repeating: "Another long item that must truncate inside the row ", count: 12)
        ))
        try await SearchTestSupport.waitUntil {
            guard let content = window.contentView else { return false }
            content.layoutSubtreeIfNeeded()
            return self.allViews(in: content).filter {
                $0.accessibilityIdentifier().hasPrefix("PasteQueueEntry-")
            }.count == 2
        }
        XCTAssertEqual(window.frame.width, PasteQueuePanelController.regularWidth, accuracy: 0.5)

        window.orderOut(nil)
        XCTAssertTrue(queue.entries.isEmpty, "A real close ends this queue before it can be reopened.")

        let nextQueue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        _ = nextQueue.startCollecting()
        nextQueue.enqueue(queueEntry(byte: 3, title: String(repeating: "Restored long content ", count: 20)))
        let restored = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: nextQueue, paste: fixture.service(system: .unavailable))
        )
        addTeardownBlock { restored.close() }
        restored.window?.setFrame(
            NSRect(x: 0, y: 0, width: 1_200, height: 300),
            display: false
        )
        restored.show()
        XCTAssertEqual(
            try XCTUnwrap(restored.window).frame.width,
            PasteQueuePanelController.regularWidth,
            accuracy: 0.5
        )
    }

    func testQueuePanelMarksOnlyTheDefaultVisibleItemForFIFOAndLIFO() throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let entries = [
            queueEntry(byte: 1, title: "First"),
            queueEntry(byte: 2, title: "Second"),
            queueEntry(byte: 3, title: "Third"),
        ]
        entries.forEach(queue.enqueue)

        func assertPresentation(order: PasteQueueOrder, defaultEntry: PasteQueueEntry) throws {
            queue.order = order
            let controller = PasteQueuePanelController(
                coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable)))
            addTeardownBlock { controller.close() }
            let content = try XCTUnwrap(controller.window?.contentView)
            content.layoutSubtreeIfNeeded()
            let rows = allViews(in: content).compactMap { $0 as? NSButton }.filter {
                $0.accessibilityIdentifier().hasPrefix("PasteQueueEntry-")
            }
            XCTAssertEqual(rows.count, entries.count)
            XCTAssertFalse(allViews(in: content).contains {
                $0.accessibilityIdentifier() == "PasteQueueNext"
            })
            XCTAssertEqual(
                rows.filter { ($0.accessibilityLabel() ?? "").contains("default Command-V item") }.count,
                1
            )
            let defaultRow = try XCTUnwrap(rows.first {
                $0.accessibilityIdentifier() == "PasteQueueEntry-\(defaultEntry.id.uuidString)"
            })
            XCTAssertTrue((defaultRow.accessibilityLabel() ?? "").contains("default Command-V item"))
            XCTAssertEqual(defaultRow.layer?.borderWidth, 1)
            XCTAssertTrue(rows.allSatisfy { $0.isEnabled && $0.target != nil && $0.action != nil })

            let header = try XCTUnwrap(allViews(in: content).first {
                $0.accessibilityIdentifier() == "PasteQueueHeader"
            })
            let count = try XCTUnwrap(allViews(in: content).first {
                $0.accessibilityIdentifier() == "PasteQueueCount"
            })
            XCTAssertEqual(count.accessibilityRole(), .staticText)
            XCTAssertTrue(count.isAccessibilityElement())
            let firstPosition = try XCTUnwrap(allViews(in: content).first {
                $0.accessibilityIdentifier() == "PasteQueueEntryPosition-\(defaultEntry.id.uuidString)"
            })
            XCTAssertFalse(firstPosition.isAccessibilityElement())
            let countCenter = count.convert(
                NSPoint(x: count.bounds.midX, y: count.bounds.midY), to: header)
            let positionCenter = firstPosition.convert(
                NSPoint(x: firstPosition.bounds.midX, y: firstPosition.bounds.midY), to: defaultRow)
            XCTAssertEqual(countCenter.y, header.bounds.midY, accuracy: 0.5)
            XCTAssertEqual(positionCenter.y, defaultRow.bounds.midY, accuracy: 0.5)
        }

        try assertPresentation(order: .firstInFirstOut, defaultEntry: entries[0])
        try assertPresentation(order: .lastInFirstOut, defaultEntry: entries[2])
    }

    func testQueuePanelRefreshesTheSurvivingFirstRowsPositionAndDefaultPresentation() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let entries = [
            queueEntry(byte: 1, title: "First"),
            queueEntry(byte: 2, title: "Second"),
            queueEntry(byte: 3, title: "Third"),
        ]
        entries.forEach(queue.enqueue)
        let controller = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable)),
            reducesMotion: { false }
        )
        addTeardownBlock { controller.close() }
        controller.show()
        let content = try XCTUnwrap(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        let originalSecond = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "PasteQueueEntry-\(entries[1].id.uuidString)"
        })

        XCTAssertTrue(queue.remove(entryID: entries[0].id))

        try await SearchTestSupport.waitUntil {
            content.layoutSubtreeIfNeeded()
            return (originalSecond.accessibilityLabel() ?? "").contains("item 1 of 2, default Command-V item")
        }
        let survivingSecond = try XCTUnwrap(allViews(in: content).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "PasteQueueEntry-\(entries[1].id.uuidString)"
        })
        XCTAssertTrue(survivingSecond === originalSecond, "Animated removal should update the surviving native row in place.")
        XCTAssertEqual(survivingSecond.layer?.borderWidth, 1)
        XCTAssertTrue(survivingSecond.toolTip?.contains("Default ⌘V item") == true)
        let position = try XCTUnwrap(allViews(in: survivingSecond).first {
            $0.accessibilityIdentifier() == "PasteQueueEntryPosition-\(entries[1].id.uuidString)"
        })
        XCTAssertEqual(position.accessibilityValue() as? String, "1")
        let title = try XCTUnwrap(allViews(in: survivingSecond).compactMap { $0 as? NSTextField }.first {
            $0.stringValue == entries[1].displayTitle
        })
        XCTAssertTrue(NSFontManager.shared.traits(of: try XCTUnwrap(title.font)).contains(.boldFontMask))
    }

    func testQueueCountGlyphsAreCenteredInsideOneAndTwoDigitCapsules() throws {
        let fixture = try PasteFixture(self)
        for entryCount in [1, 12] {
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
            for index in 0..<entryCount {
                queue.enqueue(queueEntry(byte: UInt8(index), title: "Item \(index + 1)"))
            }
            let controller = PasteQueuePanelController(
                coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable)))
            addTeardownBlock { controller.close() }
            let window = try XCTUnwrap(controller.window)
            window.appearance = NSAppearance(named: .aqua)
            controller.show()
            window.display()
            let content = try XCTUnwrap(window.contentView)
            content.layoutSubtreeIfNeeded()
            content.display()
            let count = try XCTUnwrap(allViews(in: content).first {
                $0.accessibilityIdentifier() == "PasteQueueCount"
            })

            let glyph = try glyphBounds(in: count)
            XCTAssertEqual(glyph.midX, count.bounds.midX, accuracy: 1,
                           "\(entryCount)-digit queue count must be visually centered horizontally")
            XCTAssertEqual(glyph.midY, count.bounds.midY, accuracy: 1,
                           "\(entryCount)-digit queue count must be visually centered vertically")
        }
    }

    func testQueuePanelTitleDragHandleWinsTheNativeWindowHitTest() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let originalScreen = try XCTUnwrap(
            QueueWindowPlacement.visibleFrame(
                for: window.frame, among: NSScreen.screens.map(\.visibleFrame)))
        try await dragQueueWindow(from: handle, in: window, by: NSPoint(x: 18, y: 12))
        let expectedHandleFrame = QueueWindowPlacement.fitted(
            NSRect(
                x: originalOrigin.x + 18, y: originalOrigin.y + 12,
                width: window.frame.width, height: window.frame.height),
            to: originalScreen)
        XCTAssertEqual(window.frame.origin.x, expectedHandleFrame.minX, accuracy: 1)
        XCTAssertEqual(window.frame.origin.y, expectedHandleFrame.minY, accuracy: 1)

        window.setFrameOrigin(originalOrigin)
        let title = try XCTUnwrap(allViews(in: content).first {
            $0.accessibilityIdentifier() == "PasteQueueWindowTitle"
        })
        try await dragQueueWindow(from: title, in: window, by: NSPoint(x: -18, y: 12))
        let expectedTitleFrame = QueueWindowPlacement.fitted(
            NSRect(
                x: originalOrigin.x - 18, y: originalOrigin.y + 12,
                width: window.frame.width, height: window.frame.height),
            to: originalScreen)
        XCTAssertEqual(window.frame.origin.x, expectedTitleFrame.minX, accuracy: 1)
        XCTAssertEqual(window.frame.origin.y, expectedTitleFrame.minY, accuracy: 1)

        let visible = try XCTUnwrap(
            QueueWindowPlacement.visibleFrame(
                for: window.frame, among: NSScreen.screens.map(\.visibleFrame)))
        try await dragQueueWindow(
            from: title, in: window, by: NSPoint(x: visible.width * 2, y: 0)
        ) {
            let draggedX = window.frame.minX
            [self.entry(byte: 1), self.entry(byte: 2), self.entry(byte: 3)].forEach(queue.enqueue)
            try await SearchTestSupport.waitUntil { window.frame.height > 300 }
            XCTAssertEqual(
                window.frame.minX, draggedX, accuracy: 1,
                "A copy that resizes the queue while it is being dragged must not snap it away from the pointer."
            )
        }
        XCTAssertTrue(
            visible.insetBy(dx: QueueWindowPlacement.edgeInset, dy: QueueWindowPlacement.edgeInset)
                .contains(window.frame),
            "A free drag may cross screens, but its release must leave the whole queue visible."
        )
    }

    func testQueuePanelCopiedInsteadRetainsTheItemUntilTheRecoveryActionConfirmsItWasPasted() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let queued = entry(byte: 1)
        queue.enqueue(queued)
        let use = try XCTUnwrap(queue.beginUse(entryID: queued.id, action: .paste, target: nil))
        queue.finish(useID: use.id, outcome: .copiedInstead(.targetChanged))
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        let content = try XCTUnwrap(panel.window?.contentView)
        panel.show()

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
        try await SearchTestSupport.waitUntil { panel.window?.isVisible == false }

        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertEqual(panel.window?.isVisible, false)
    }

    func testRemovingARefusedStaleItemClosesTheNowEmptyQueue() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        _ = queue.startCollecting()
        let queued = entry(byte: 1)
        queue.enqueue(queued)
        let use = try XCTUnwrap(queue.beginUse(entryID: queued.id, action: .paste, target: nil))
        queue.finish(useID: use.id, outcome: .refused(.stale))
        let panel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        )
        addTeardownBlock { panel.close() }
        panel.show()
        let remove = try XCTUnwrap(
            allViews(in: try XCTUnwrap(panel.window?.contentView)).compactMap { $0 as? NSButton }.first {
                $0.accessibilityIdentifier() == "PasteQueueManualDone"
            }
        )

        remove.performClick(nil)
        try await SearchTestSupport.waitUntil { panel.window?.isVisible == false }

        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertFalse(queue.isCollecting)
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testQueuePanelKeepsItsMovedTopEdgeWhileSizingAndClosingEndsTheQueue() async throws {
        let fixture = try PasteFixture(self)
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        let queued = entry(byte: 1)
        queue.enqueue(queued)
        let observation = queue.startCollecting()
        let request = queue.requestGeneration
        let coordinator = PasteQueueCoordinator(queue: queue, paste: fixture.service(system: .unavailable))
        let panel = PasteQueuePanelController(coordinator: coordinator)
        addTeardownBlock { panel.close() }
        panel.show()
        let window = try XCTUnwrap(panel.window)
        let visible = try XCTUnwrap(
            QueueWindowPlacement.visibleFrame(
                for: window.frame, among: NSScreen.screens.map(\.visibleFrame)))
        let safe = visible.insetBy(dx: QueueWindowPlacement.edgeInset, dy: QueueWindowPlacement.edgeInset)
        let oneRowHeight = window.frame.height
        XCTAssertLessThan(oneRowHeight, 270, "One queued item should not leave a large empty panel")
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
        try await SearchTestSupport.waitUntil { window.frame.height >= oneRowHeight + 120 }

        XCTAssertEqual(window.frame.minX, movedOrigin.x, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, movedTop, accuracy: 1, "Growing the queue must keep the dragged top edge fixed")

        window.setFrameOrigin(NSPoint(x: visible.maxX - 40, y: visible.minY - 100))
        panel.show()
        XCTAssertTrue(safe.contains(window.frame), "Reopening must recover a queue that was partly off screen.")

        window.setFrameOrigin(NSPoint(x: visible.maxX + 200, y: visible.maxY + 200))
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        XCTAssertTrue(
            safe.contains(window.frame),
            "Changing the display layout or Dock must bring the whole queue back into a visible frame."
        )

        panel.close()

        XCTAssertFalse(queue.isCollecting)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(queue.phase, .inactive)
        XCTAssertFalse(queue.acceptsCapture(observationGeneration: observation))
        XCTAssertFalse(queue.acceptsRequest(generation: request))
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

        let three = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        _ = three.startCollecting()
        three.enqueue(sampleEntry(1, "周报开头", "各位好，下面是本周产品进展与下周计划。"))
        three.enqueue(sampleEntry(2, "项目链接", "https://example.com/review"))
        three.enqueue(sampleEntry(3, "交付日期", "12 月 18 日（周五）"))
        let threePanel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: three, paste: fixture.service(system: .unavailable))
        )
        try await attachPanelSnapshot(threePanel, named: "Queue-04-Three-Items")

        three.order = .lastInFirstOut
        try await attachPanelSnapshot(threePanel, named: "Queue-04-Three-Items-LIFO")

        let two = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        _ = two.startCollecting()
        two.enqueue(sampleEntry(4, "周报开头", "各位好，下面是本周产品进展与下周计划。"))
        two.enqueue(sampleEntry(5, "交付日期", "12 月 18 日（周五）"))
        let twoPanel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: two, paste: fixture.service(system: .unavailable))
        )
        try await attachPanelSnapshot(twoPanel, named: "Queue-05-Two-Items")

        let empty = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        _ = empty.startCollecting()
        let emptyPanel = PasteQueuePanelController(
            coordinator: PasteQueueCoordinator(queue: empty, paste: fixture.service(system: .unavailable))
        )
        try await attachPanelSnapshot(emptyPanel, named: "Queue-06-Empty")

        let paused = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let terminal = PasteQueueSession(storeIdentity: terminalIdentity, isWindowVisible: { true })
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
        terminalPanel.show()
        await terminalCoordinator.take(entryID: terminalEntry.id, action: .paste, target: .terminal)
        try await attachPanelSnapshot(terminalPanel, named: "Queue-11-Terminal-Confirmation")

        [threePanel, twoPanel, emptyPanel, pausedPanel, terminalPanel].forEach { $0.close() }
    }

    func testLastSuccessfulPasteClosesWithoutLeavingACompletionWindow() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data("final queued item".utf8))]])
        let storeIdentity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .textEdit
        let queue = PasteQueueSession(storeIdentity: storeIdentity, isWindowVisible: { true })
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
        }

        XCTAssertFalse(queue.isCollecting)
        XCTAssertFalse(NSApp.windows.contains {
            $0.identifier?.rawValue == "PasteQueueCompletionPanel" && $0.isVisible
        })
    }

    func testConfirmedTerminalCommandStillChecksReturnBeforeSendingOrRemoving() async throws {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[(
            "public.utf8-plain-text", Data("echo one\necho two".utf8)
        )]])
        let identity = try await fixture.controller.identity()
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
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
        PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
    }

    private func entry(byte: UInt8) -> PasteQueueEntry {
        PasteQueueEntry(
            storeIdentity: identity,
            ref: ContentRef(itemID: ItemID(), facet: .history, version: ContentVersion(), digest: Data([byte])),
            expectedKind: .text, source: .manual
        )
    }

    private func queueEntry(byte: UInt8, title: String) -> PasteQueueEntry {
        PasteQueueEntry(
            storeIdentity: identity,
            ref: ContentRef(itemID: ItemID(), facet: .history, version: ContentVersion(), digest: Data([byte])),
            expectedKind: .text,
            displayTitle: title,
            source: .manual
        )
    }

    private func glyphBounds(in view: NSView) throws -> NSRect {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let horizontalInset = Int(ceil(2 * scale))
        let horizontalRange = horizontalInset..<(bitmap.pixelsWide - horizontalInset)
        let verticalRange = 0..<bitmap.pixelsHigh
        func compositedChannels(atX x: Int, y: Int) -> [CGFloat]? {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
            let alpha = color.alphaComponent
            return [
                color.redComponent * alpha + (1 - alpha),
                color.greenComponent * alpha + (1 - alpha),
                color.blueComponent * alpha + (1 - alpha),
            ]
        }
        var ink = [NSPoint]()
        for x in horizontalRange {
            for y in verticalRange {
                guard let channels = compositedChannels(atX: x, y: y) else { continue }
                let luminance = 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
                guard luminance < 0.5 else { continue }
                ink.append(NSPoint(x: CGFloat(x) / scale, y: CGFloat(y) / scale))
            }
        }
        let minX = try XCTUnwrap(ink.map(\.x).min())
        let maxX = try XCTUnwrap(ink.map(\.x).max())
        let minY = try XCTUnwrap(ink.map(\.y).min())
        let maxY = try XCTUnwrap(ink.map(\.y).max())
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func queueButton(labelPrefix: String, in controller: PasteQueuePanelController) throws -> NSButton {
        return try XCTUnwrap(allViews(in: try XCTUnwrap(controller.window?.contentView)).compactMap {
            $0 as? NSButton
        }.first {
            ($0.accessibilityLabel() ?? "").hasPrefix(labelPrefix + ",")
        })
    }

    private func clickQueueRow(_ row: NSButton, count: Int, timestamp: TimeInterval) throws {
        let window = try XCTUnwrap(row.window)
        let point = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: timestamp,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        row.mouseDown(with: try event(.leftMouseDown))
        NSApp.discardEvents(matching: .leftMouseUp, before: nil)
    }

    private func queueRowLabels(in controller: PasteQueuePanelController) -> [String] {
        allViews(in: controller.window?.contentView ?? NSView()).compactMap { view in
            guard let button = view as? NSButton,
                  button.accessibilityIdentifier().hasPrefix("PasteQueueEntry-") else { return nil }
            return button.accessibilityLabel()
        }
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

    private func dragQueueWindow(
        from view: NSView, in window: NSWindow, by delta: NSPoint,
        whileDragging: (() async throws -> Void)? = nil
    ) async throws {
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
        try await whileDragging?()
        window.sendEvent(try event(.leftMouseUp, at: end, number: 3))
    }

    private func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }
}
