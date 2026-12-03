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
        XCTAssertTrue(allViews(in: content).compactMap { $0 as? NSTextField }.contains {
            $0.stringValue.contains("choose a clip") && $0.stringValue.contains("Add to Paste Queue")
        })
    }

    func testQueuePanelLaysOutLongRowsAndActionsInsideAScrollingViewportWithoutShowingTheWindow() throws {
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
            $0.documentView is NSStackView
        })
        scroll.layoutSubtreeIfNeeded()
        content.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(scroll.documentView as? NSStackView)
        let firstRow = try XCTUnwrap(document.arrangedSubviews.first)
        let visibleRect = scroll.documentVisibleRect
        let rowRect = firstRow.convert(firstRow.bounds, to: document)

        XCTAssertFalse(window.isVisible, "Layout must not require presenting or focusing the queue panel")
        XCTAssertGreaterThan(scroll.contentView.bounds.width, 300)
        XCTAssertEqual(document.frame.width, scroll.contentView.bounds.width, accuracy: 1)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height, "Many rows must scroll vertically")
        XCTAssertTrue(visibleRect.intersects(rowRect), "The first queue row must start inside the visible viewport")

        let buttons = allViews(in: firstRow).compactMap { $0 as? NSButton }
        let paste = try XCTUnwrap(buttons.first { ($0.accessibilityLabel() ?? "").hasPrefix(longTitle + ",") })
        let copy = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Copy \(longTitle)" })
        let moveUp = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Move \(longTitle) up" })
        let moveDown = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Move \(longTitle) down" })
        let remove = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Remove \(longTitle)" })

        XCTAssertGreaterThanOrEqual(paste.frame.width, 80)
        XCTAssertGreaterThanOrEqual(copy.frame.width, 50)
        for button in [paste, copy, moveUp, moveDown, remove] {
            XCTAssertGreaterThanOrEqual(button.frame.height, 24)
            let frameInDocument = button.convert(button.bounds, to: document)
            XCTAssertGreaterThanOrEqual(frameInDocument.minX, visibleRect.minX - 1)
            XCTAssertLessThanOrEqual(frameInDocument.maxX, visibleRect.maxX + 1)
        }
        for button in [moveUp, moveDown, remove] {
            XCTAssertGreaterThanOrEqual(button.frame.width, 28)
        }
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

    private func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }
}
