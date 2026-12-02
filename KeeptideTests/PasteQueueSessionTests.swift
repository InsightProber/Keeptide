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
        coordinator.useTemplate = { _, use, _ in
            templateSession = coordinator.beginTemplateSession(useID: use.id, target: nil)
        }

        await coordinator.take(entryID: queued.id, action: .paste, target: nil)
        XCTAssertEqual(templateSession?.isOpen, true)
        queue.stopAndClear()
        XCTAssertEqual(templateSession?.isOpen, false)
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
}
