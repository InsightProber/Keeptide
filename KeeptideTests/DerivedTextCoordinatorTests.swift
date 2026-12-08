import CoreGraphics
import XCTest
@testable import Keeptide

/// Derived text made for items and kept beside them: one job per item and operation, saved once when it ends, against
/// a real temporary store and a recognizer the test drives.
@MainActor
final class DerivedTextCoordinatorTests: XCTestCase {
    private let info = GenerationInfo(engine: "On this Mac", model: "test")
    /// Who answers a request to a cloud model, and what it used.
    private let cloudInfo = GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5")
    private let cloudUsage = GenerationUsage(inputTokens: 120, outputTokens: 30)

    func testRecognizedTextIsSavedBesideItsItemWhenTheJobFinishes() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        let job = try XCTUnwrap(coordinator.extractText(from: source, keepingLineBreaks: false))

        XCTAssertEqual(job.lane, .onDevice)
        XCTAssertEqual(job.priority, .user)
        XCTAssertTrue(coordinator.job(for: source, operation: .extractText) === job)
        XCTAssertNil(coordinator.job(for: source, operation: .translate))
        let engine = try await started(recognizer, 0)
        engine.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the result is saved") { hasSettled(coordinator, source) }
        guard case .saved(let saved)? = coordinator.outcome(for: source, operation: .extractText) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: source, operation: .extractText)))")
        }
        XCTAssertEqual(saved.text, "Quarterly plan")
        XCTAssertEqual(saved.operation, .extractText)
        XCTAssertFalse(saved.keepsLineBreaks)
        XCTAssertEqual(recognizer.layouts, [false])
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read, saved)
        XCTAssertNil(coordinator.job(for: source, operation: .extractText), "The job leaves when it ends")
    }

    func testWhatAnEarlierJobSavedIsReadForExactlyItsContent() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Earlier", into: controller)
        let other = try await insertClip("Other", into: controller)
        var changed = source
        changed.digest = Data(repeating: 9, count: 32)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Saved before"), .finished(.completed))
        await waitUntil("the result is saved") { hasSettled(coordinator, source) }

        let saved = await coordinator.savedResult(for: source, operation: .extractText)
        let none = await coordinator.savedResult(for: other, operation: .extractText)
        let stale = await coordinator.savedResult(for: changed, operation: .extractText)

        XCTAssertEqual(saved?.text, "Saved before")
        XCTAssertNil(none)
        XCTAssertNil(stale, "The item's content has changed since")
    }

    func testAnImageWithoutTextIsRememberedAndKeptAsSo() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Blank", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .finished(.completed))

        await waitUntil("the job ended") { hasSettled(coordinator, source) }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .noText)
        await coordinator.stopAndDrain()
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "", "That it has no text is kept")
    }

    func testAFailureIsRememberedAndNothingIsSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Damaged", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")

        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        engine.send(.started(info))
        engine.end(throwing: failure)

        await waitUntil("the job ended") { hasSettled(coordinator, source) }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .failed(failure))
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertNil(read)
    }

    func testStoppingAJobLeavesWhatTheEarlierOneMade() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first result is saved") { hasSettled(coordinator, source) }
        let earlier = try XCTUnwrap(coordinator.outcome(for: source, operation: .extractText))
        XCTAssertTrue(coordinator.showsLatestEnding(for: source, operation: .extractText))

        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        second.send(.started(info))
        coordinator.stop(source, operation: .extractText)

        await waitUntil("the second job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertTrue(second.wasCancelled)
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), earlier,
                       "What the item showed before the stopped job, it shows again")
        XCTAssertFalse(coordinator.showsLatestEnding(for: source, operation: .extractText),
                       "It is not how the latest job ended")
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "Total 12.80")
        XCTAssertEqual(read?.keepsLineBreaks, true)
    }

    func testAJobStoppedBeforeTheEarlierOneWasSavedLeavesWhatThatSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let first = try await started(recognizer, 0)
        let busy = try await occupyWriter(of: controller)
        first.send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first job ended") { coordinator.job(for: source, operation: .extractText) == nil }

        // While the first job's text waits for the store, a second job starts and is stopped.
        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        coordinator.stop(source, operation: .extractText)
        await waitUntil("the second job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertTrue(second.wasCancelled)
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText),
                       .saving("Total 12.80", DerivedTextRequest(source: source, operation: .extractText,
                                                                 keepsLineBreaks: true), status: .complete))

        try await busy.value
        await waitUntil("the first job's text is saved") {
            if case .saved(let saved)? = coordinator.outcome(for: source, operation: .extractText) {
                return saved.text == "Total 12.80"
            }
            return false
        }
    }

    func testTextIsRecognizedWhenAskedForOnlyIfNothingWasMadeOfIt() async throws {
        let (controller, store) = try await makeStore()
        let kept = try await insertClip("Kept", into: controller)
        let fresh = try await insertClip("Fresh", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Kept from before"]),
                                 for: DerivedTextRequest(source: kept, operation: .extractText, keepsLineBreaks: true))
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractTextUnlessMade(from: kept, keepingLineBreaks: true)
        coordinator.extractTextUnlessMade(from: fresh, keepingLineBreaks: false)
        coordinator.extractTextUnlessMade(from: fresh, keepingLineBreaks: false)

        XCTAssertTrue(coordinator.isWaitingToStart(fresh, operation: .extractText), "What was kept is read first")
        let engine = try await started(recognizer, 0)
        XCTAssertFalse(coordinator.isWaitingToStart(fresh, operation: .extractText))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [false], "Once, and only for the item nothing was kept of")
        XCTAssertNil(coordinator.job(for: kept, operation: .extractText))
        XCTAssertFalse(coordinator.isWaitingToStart(kept, operation: .extractText))

        // Text made in this session counts as made too; only a failure is tried again.
        engine.send(.started(info), .delta("Fresh text"), .finished(.completed))
        await waitUntil("the result is saved") { hasSettled(coordinator, fresh) }
        coordinator.extractTextUnlessMade(from: fresh, keepingLineBreaks: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [false])
    }

    func testStoppingARequestWaitingOnTheStoreStartsNothing() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Fresh", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true)
        coordinator.stop(source, operation: .extractText)

        XCTAssertFalse(coordinator.isWaitingToStart(source, operation: .extractText))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recognizer.layouts, [])
    }

    func testAskingAgainWhileTheStoreIsReadTakesTheLatestLayout() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Fresh", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true)
        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: false)

        _ = try await started(recognizer, 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [false], "Once, in the layout asked for last")
    }

    func testAStoppedJobsTextTheStoreDidntTakeLeavesWhatTheEarlierSaveCameTo() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let first = try await started(recognizer, 0)
        let busy = try await occupyWriter(of: controller)
        first.send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first job ended") { coordinator.job(for: source, operation: .extractText) == nil }

        // While the first job's text waits for the store, a second job catches part of a text and is stopped. The
        // store keeps the first, whole text, and not the second's part of one.
        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        second.send(.started(info), .delta("Total"))
        await waitUntil("the second job has text") {
            coordinator.job(for: source, operation: .extractText)?.snapshot.hasText == true
        }
        coordinator.stop(source, operation: .extractText)
        await waitUntil("the second job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        try await busy.value

        await waitUntil("the item shows what the first save came to") {
            if case .saved(let saved)? = coordinator.outcome(for: source, operation: .extractText) {
                return saved.text == "Total 12.80"
            }
            return false
        }
    }

    func testAskingAgainForTextThatFailedTriesAgain() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Damaged", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        engine.send(.started(info))
        engine.end(throwing: failure)
        await waitUntil("the job failed") { hasSettled(coordinator, source) }

        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true)

        _ = try await started(recognizer, 1)
    }

    func testAskingAgainAfterAFailureStartsNothingWhenTheStoreKeptText() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Kept", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Kept from before"]),
                                 for: DerivedTextRequest(source: source, operation: .extractText, keepsLineBreaks: true))
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        coordinator.extractText(from: source, keepingLineBreaks: false)
        let engine = try await started(recognizer, 0)
        engine.send(.started(info))
        engine.end(throwing: failure)
        await waitUntil("the job failed") { hasSettled(coordinator, source) }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .failed(failure),
                       "Nothing was made of it in this session")

        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: false)

        XCTAssertTrue(coordinator.isWaitingToStart(source, operation: .extractText), "What was kept is read first")
        await waitUntil("the store was read") { !coordinator.isWaitingToStart(source, operation: .extractText) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [false], "The text kept from before stands")
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "Kept from before")
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .failed(failure),
                       "What it shows stays, as the column shows the failure beside what was kept")
    }

    func testTooManyRequestsSaysWhenTryingAgainMayHelp() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Busy", into: controller)
        let recognizer = ScriptedRecognizer()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCoordinator(controller, store, recognizer, now: { clock.now })
        let limited = GenerationError(kind: .rateLimited, message: "Too many requests. Try again in 20 seconds.",
                                      retryAfter: .seconds(20))
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        engine.send(.started(info))
        clock.now += 5
        engine.end(throwing: limited)
        await waitUntil("the job failed") { hasSettled(coordinator, source) }

        // From when the provider turned it away, as this Mac's clock had it, rather than from when it was asked.
        var stamped = limited
        stamped.notBefore = Date(timeIntervalSinceReferenceDate: 800_000_025)
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .failed(stamped))
    }

    func testTooManyRequestsBesideTextMadeBeforeSaysWhenTryingAgainMayHelp() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCoordinator(controller, store, recognizer, now: { clock.now })
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first result is saved") { hasSettled(coordinator, source) }
        let limited = GenerationError(kind: .rateLimited, message: "Too many requests. Try again in 2 minutes.",
                                      retryAfter: .seconds(90))

        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 1)
        engine.send(.started(info))
        engine.end(throwing: limited)
        await waitUntil("the second job failed") {
            coordinator.failure(for: source, operation: .extractText) != nil
        }

        var stamped = limited
        stamped.notBefore = Date(timeIntervalSinceReferenceDate: 800_000_090)
        XCTAssertEqual(coordinator.failure(for: source, operation: .extractText), stamped)
    }

    func testAFailureWithNoWaitSaysNothingOfWhenToTryAgain() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCoordinator(controller, store, recognizer, now: { clock.now })
        let failures = [
            GenerationError(kind: .rateLimited, message: "Too many requests. Try again shortly."),
            GenerationError(kind: .overloaded, message: "The provider is busy.", retryAfter: .seconds(20)),
        ]
        for (index, failure) in failures.enumerated() {
            let source = try await insertClip("Clip \(index)", into: controller)
            coordinator.extractText(from: source, keepingLineBreaks: true)
            let engine = try await started(recognizer, index)
            engine.send(.started(info))
            engine.end(throwing: failure)
            await waitUntil("the job failed") { hasSettled(coordinator, source) }

            XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .failed(failure))
        }
    }

    func testAFailureLeavesTheTextMadeBeforeAndSaysWhyWhileItIsTheLatestEnding() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first result is saved") { hasSettled(coordinator, source) }
        let made = try XCTUnwrap(coordinator.outcome(for: source, operation: .extractText))
        XCTAssertNil(coordinator.failure(for: source, operation: .extractText))
        let madeEnding = try XCTUnwrap(coordinator.latestEnding(for: source, operation: .extractText))

        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        second.send(.started(info))
        second.end(throwing: failure)

        await waitUntil("the second job failed") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertEqual(coordinator.failure(for: source, operation: .extractText), failure)
        let failedEnding = try XCTUnwrap(coordinator.latestEnding(for: source, operation: .extractText))
        XCTAssertNotEqual(failedEnding, madeEnding, "The failure is an ending of its own")
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), made, "The text made before stays")
        XCTAssertEqual(coordinator.cardState(for: source, operation: .extractText).outcome, made)
        XCTAssertFalse(coordinator.showsLatestEnding(for: source, operation: .extractText),
                       "The latest job didn't make the text")
        var read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "Total 12.80")

        // A job stopped since leaves the text, and the failure is no longer how the latest job ended.
        coordinator.extractText(from: source, keepingLineBreaks: false)
        _ = try await started(recognizer, 2)
        coordinator.stop(source, operation: .extractText)
        await waitUntil("the third job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), made)
        XCTAssertNil(coordinator.failure(for: source, operation: .extractText))
        XCTAssertNil(coordinator.latestEnding(for: source, operation: .extractText), "What it shows isn't the latest")

        // Failed again, then made: the new text, and no failure.
        coordinator.extractText(from: source, keepingLineBreaks: false)
        let fourth = try await started(recognizer, 3)
        fourth.end(throwing: failure)
        await waitUntil("the fourth job failed") {
            coordinator.failure(for: source, operation: .extractText) == failure
        }
        coordinator.extractText(from: source, keepingLineBreaks: false)
        try await started(recognizer, 4).send(.started(info), .delta("Total 12.80 EUR"), .finished(.completed))
        await waitUntil("the new text is saved") {
            if case .saved(let saved)? = coordinator.outcome(for: source, operation: .extractText) {
                return saved.text == "Total 12.80 EUR"
            }
            return false
        }
        XCTAssertNil(coordinator.failure(for: source, operation: .extractText))
        read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "Total 12.80 EUR")
    }

    func testAFailureWhileTheTextMadeBeforeIsSavedLeavesWhatThatSaveCameTo() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        let busy = try await occupyWriter(of: controller)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first job ended") { coordinator.job(for: source, operation: .extractText) == nil }

        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        second.send(.started(info))
        second.end(throwing: failure)
        await waitUntil("the second job failed") { coordinator.failure(for: source, operation: .extractText) != nil }
        guard case .saving("Total 12.80", _, _)? = coordinator.outcome(for: source, operation: .extractText) else {
            return XCTFail("The text being saved stays: \(String(describing: coordinator.outcome(for: source, operation: .extractText)))")
        }
        try await busy.value

        await waitUntil("the first save landed") {
            if case .saved(let saved)? = coordinator.outcome(for: source, operation: .extractText) {
                return saved.text == "Total 12.80"
            }
            return false
        }
        XCTAssertEqual(coordinator.failure(for: source, operation: .extractText), failure,
                       "It still says why the latest job made nothing")
    }

    func testAFailureOverTextTheStoreThenRefusesIsWhatTheItemShows() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let current = try await controller.identity()
        let recognizer = ScriptedRecognizer()
        // The library is another one now: nothing this coordinator makes is kept.
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    identity: StoreIdentity(storeID: current.storeID, generation: UUID()))
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        let busy = try await occupyWriter(of: controller)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        coordinator.extractText(from: source, keepingLineBreaks: false)
        try await started(recognizer, 1).end(throwing: failure)
        await waitUntil("the second job failed") { coordinator.failure(for: source, operation: .extractText) != nil }
        let failedEnding = try XCTUnwrap(coordinator.latestEnding(for: source, operation: .extractText))
        try await busy.value

        // The store didn't take the text the failure left: the failure is what the item shows, as its latest ending.
        await waitUntil("the first save was refused") {
            coordinator.outcome(for: source, operation: .extractText) == .failed(failure)
        }
        XCTAssertEqual(coordinator.latestEnding(for: source, operation: .extractText), failedEnding)
        XCTAssertNil(coordinator.failure(for: source, operation: .extractText), "Nothing made is left to say it over")
    }

    func testAWholeTextTheStoreDidntTakeLeavesWhatWasMadeBeforeAndSaysWhy() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first result is saved") { hasSettled(coordinator, source) }
        let made = try XCTUnwrap(coordinator.outcome(for: source, operation: .extractText))
        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        // Meanwhile the item goes, so the store doesn't take what the second job makes; it may yet come back.
        let identity = try await controller.identity()
        let permit = try await StoreSafetyGate(controller: controller).permit(.maintenance)
        _ = try await LifecycleService(controller: controller).remove(ref: source, at: Date(), expecting: identity,
                                                                      permit: permit)

        second.send(.started(info), .delta("Total 12.80 EUR"), .finished(.completed))

        await waitUntil("the second save was refused") {
            coordinator.failure(for: source, operation: .extractText) != nil
        }
        XCTAssertEqual(coordinator.failure(for: source, operation: .extractText), .contentUnavailable)
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), made, "What was made before stays")
        XCTAssertNotNil(coordinator.latestEnding(for: source, operation: .extractText))
    }

    func testFindingNoTextForAnItemThatWentMeanwhileLeavesWhatWasMadeBeforeAndSaysWhy() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first result is saved") { hasSettled(coordinator, source) }
        let made = try XCTUnwrap(coordinator.outcome(for: source, operation: .extractText))
        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        // Meanwhile the item goes to Recently Deleted, so the store can't let go of what it kept, which comes back with
        // the item.
        let identity = try await controller.identity()
        let permit = try await StoreSafetyGate(controller: controller).permit(.maintenance)
        _ = try await LifecycleService(controller: controller).remove(ref: source, at: Date(), expecting: identity,
                                                                      permit: permit)

        second.send(.started(info), .finished(.completed))

        await waitUntil("the clear was refused") { coordinator.failure(for: source, operation: .extractText) != nil }
        XCTAssertEqual(coordinator.failure(for: source, operation: .extractText), .contentUnavailable)
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), made, "What was made before stays")
    }

    func testAJobStartedWhileARequestWaitsOnTheStoreStandsInForIt() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Damaged", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        let busy = try await occupyWriter(of: controller)
        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true)
        XCTAssertTrue(coordinator.isWaitingToStart(source, operation: .extractText))

        coordinator.extractText(from: source, keepingLineBreaks: true)

        XCTAssertFalse(coordinator.isWaitingToStart(source, operation: .extractText), "The job stands in for it")
        try await started(recognizer, 0).end(throwing: failure)
        await waitUntil("the job failed") { hasSettled(coordinator, source) }
        try await busy.value
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recognizer.layouts, [true], "Recognized once, not again once the store had answered")
    }

    func testAFailureAfterNoTextWasFoundLeavesThatFinding() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Blank", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .finished(.completed))
        await waitUntil("nothing was found") { coordinator.outcome(for: source, operation: .extractText) == .noText }

        coordinator.extractText(from: source, keepingLineBreaks: false)
        try await started(recognizer, 1).end(throwing: failure)

        await waitUntil("the second job failed") { coordinator.failure(for: source, operation: .extractText) != nil }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .noText)
    }

    func testFindingNoTextReplacesTheTextMadeBefore() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Made before"), .finished(.completed))
        await waitUntil("the first result is saved") { hasSettled(coordinator, source) }

        // Recognized again, it finds nothing: that is what the image has now, here and in the store.
        coordinator.extractText(from: source, keepingLineBreaks: false)
        try await started(recognizer, 1).send(.started(info), .finished(.completed))

        await waitUntil("the second job ended") { coordinator.outcome(for: source, operation: .extractText) == .noText }
        XCTAssertTrue(coordinator.showsLatestEnding(for: source, operation: .extractText))
        await coordinator.stopAndDrain()
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "", "Nothing found replaces the text made before, and is kept as such")
    }

    func testFindingNoTextWhileTheTextMadeBeforeIsSavedLeavesNoText() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let busy = try await occupyWriter(of: controller)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Made before"), .finished(.completed))
        await waitUntil("the first job ended") { coordinator.job(for: source, operation: .extractText) == nil }

        coordinator.extractText(from: source, keepingLineBreaks: false)
        try await started(recognizer, 1).send(.started(info), .finished(.completed))
        await waitUntil("the second job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .noText,
                       "It says so at once, while the store is still busy")
        try await busy.value
        await coordinator.stopAndDrain()

        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .noText)
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "", "The text saved after its job ended doesn't outlast what a later job found")
    }

    func testANewerRequestReplacesTheOneUnderWay() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Poster", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractText(from: source, keepingLineBreaks: true)
        let first = try await started(recognizer, 0)
        first.send(.started(info))
        coordinator.extractText(from: source, keepingLineBreaks: false)

        let second = try await started(recognizer, 1)
        await waitUntil("the first job is stopped") { first.wasCancelled }
        second.send(.started(info), .delta("Newer"), .finished(.completed))
        await waitUntil("the newer result is saved") {
            if case .saved? = coordinator.outcome(for: source, operation: .extractText) { return true }
            return false
        }
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "Newer")
        XCTAssertEqual(read?.keepsLineBreaks, false)
    }

    func testAResultForAnotherStoreGenerationIsNotSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Generation", into: controller)
        let current = try await controller.identity()
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(
            controller, store, recognizer, identity: StoreIdentity(storeID: current.storeID, generation: UUID()))

        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Late"), .finished(.completed))

        await waitUntil("the job ended") { hasSettled(coordinator, source) }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .failed(.contentUnavailable))
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertNil(read)
    }

    func testTextTheLibraryCouldNotKeepIsSaidToBeNotSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Unwritable", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)

        try await controller.close()
        engine.send(.started(info), .delta("Kept nowhere"), .finished(.completed))

        await waitUntil("the job ended") { hasSettled(coordinator, source) }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText),
                       .notSaved("Kept nowhere", DerivedTextRequest(source: source, operation: .extractText,
                                                                    keepsLineBreaks: true), status: .complete),
                       "The text is still there to show and copy, in the layout it was made in")
    }

    func testAnEndedJobsTextShowsWhileItIsBeingSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        let busy = try await occupyWriter(of: controller)

        engine.send(.started(info), .delta("Total 12.80"), .finished(.completed))

        await waitUntil("the job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText),
                       .saving("Total 12.80", DerivedTextRequest(source: source, operation: .extractText,
                                                                 keepsLineBreaks: true), status: .complete),
                       "Between the job's end and the save, the item shows what the job made")
        try await busy.value
        await waitUntil("the result is saved") {
            if case .saved? = coordinator.outcome(for: source, operation: .extractText) { return true }
            return false
        }
    }

    func testAnOutcomeAndAJobBelongToTheContentTheyWereMadeFrom() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Memo", into: controller)
        var changed = source
        changed.version = ContentVersion()
        changed.digest = Data(repeating: 7, count: 32)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)

        XCTAssertNotNil(coordinator.job(for: source, operation: .extractText))
        XCTAssertNil(coordinator.job(for: changed, operation: .extractText), "The item's content has changed since")
        engine.send(.started(info), .delta("Before the edit"), .finished(.completed))
        await waitUntil("the result is saved") {
            if case .saved? = coordinator.outcome(for: source, operation: .extractText) { return true }
            return false
        }
        XCTAssertNil(coordinator.outcome(for: changed, operation: .extractText))
    }

    func testEveryCallerOfStopAndDrainWaitsForTheSavesUnderWay() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Drained", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        let busy = try await occupyWriter(of: controller)
        engine.send(.started(info), .delta("Written before closing"), .finished(.completed))
        await waitUntil("the job ended") { coordinator.job(for: source, operation: .extractText) == nil }

        async let first: Void = coordinator.stopAndDrain()
        async let second: Void = coordinator.stopAndDrain()
        await second

        guard case .saved? = coordinator.outcome(for: source, operation: .extractText) else {
            await first
            return XCTFail("The second caller went on while the save was under way")
        }
        await first
        try await busy.value
    }

    func testAJobThatEndsAsTheLibraryClosesIsNotSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Closing", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        engine.send(.started(info), .delta("Whole"), .finished(.completed))

        // Hold the main actor while the job reads its source to the end, so that its end comes once the library has
        // closed.
        holdMainThread(for: 0.3)
        await coordinator.stopAndDrain()

        await waitUntil("the job ended") { coordinator.jobs.jobs.isEmpty }
        try await assertNoResultAppears(for: source, in: store)
    }

    func testAJobThatEndsAsANewerRequestStartsIsNotSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Superseded", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let older = try await started(recognizer, 0)
        older.send(.started(info), .delta("Older"), .finished(.completed))

        // As above: the older job's end comes after the newer request.
        holdMainThread(for: 0.3)
        coordinator.extractText(from: source, keepingLineBreaks: false)

        try await started(recognizer, 1).send(.started(info))
        try await assertNoResultAppears(for: source, in: store)
        XCTAssertNil(coordinator.outcome(for: source, operation: .extractText))
    }

    func testNothingIsSavedOrStartedOnceTheLibraryCloses() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Closing", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        engine.send(.started(info), .delta("Half"))

        await coordinator.stopAndDrain()

        await waitUntil("the job is stopped") { engine.wasCancelled }
        await waitUntil("the job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertNil(coordinator.extractText(from: source, keepingLineBreaks: true))
        XCTAssertEqual(recognizer.layouts.count, 1, "No new recognition starts")
        XCTAssertNil(coordinator.outcome(for: source, operation: .extractText))
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertNil(read)
    }

    func testTheRecognizerReadsTheItemsImage() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Photo", into: controller)
        let recognizer = ScriptedRecognizer()
        let reads = ReadLog()
        let image = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let coordinator = try await makeCoordinator(controller, store, recognizer) { ref in
            reads.record(ref)
            return image
        }

        coordinator.extractText(from: source, keepingLineBreaks: true)
        _ = try await started(recognizer, 0)
        let read = try await recognizer.image(0)()

        XCTAssertEqual(reads.refs, [source])
        XCTAssertEqual(read.width, 4)
    }

    func testTheEnginesTierDecidesTheLane() async throws {
        XCTAssertEqual(EngineTier.onThisMac.lane, .onDevice)
        XCTAssertEqual(EngineTier.appleIntelligence.lane, .onDevice)
        XCTAssertEqual(EngineTier.cloud.lane, .cloud)
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Cloud", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(tier: .cloud))

        let job = coordinator.extractText(from: source, keepingLineBreaks: true)

        XCTAssertEqual(job?.lane, .cloud)
    }

    // MARK: Translation

    func testATranslationOfTheItemsTextIsSavedBesideItWithItsTarget() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let reads = ReadLog()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { ref in
                                                        reads.record(ref)
                                                        return "Quarterly plan"
                                                    })

        let job = try XCTUnwrap(coordinator.translate(source, to: Locale.Language(identifier: "zh-Hans")))

        XCTAssertEqual(job.lane, .onDevice)
        XCTAssertEqual(job.priority, .user)
        XCTAssertTrue(coordinator.job(for: source, operation: .translate) === job)
        XCTAssertNil(coordinator.job(for: source, operation: .extractText))
        let engine = try await startedTranslation(translator, 0)
        let request = try XCTUnwrap(translator.request(0))
        XCTAssertNil(request.source, "The text's languages are detected")
        XCTAssertEqual(request.target, Locale.Language(identifier: "zh-Hans"))
        let text = try await request.text()
        XCTAssertEqual(text, "Quarterly plan", "It translates the item's own text")
        XCTAssertEqual(reads.refs, [source])
        engine.send(.started(info), .expecting(paragraphs: 1), .delta("季度计划"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        guard case .saved(let saved)? = coordinator.outcome(for: source, operation: .translate) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: source, operation: .translate)))")
        }
        XCTAssertEqual(saved.text, "季度计划")
        XCTAssertEqual(saved.operation, .translate)
        XCTAssertEqual(saved.targetLanguage, "zh-Hans")
        XCTAssertNil(saved.sourceLanguage, "A detected language isn't kept as if a person had chosen it")
        let read = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(read, saved)
        XCTAssertNil(coordinator.outcome(for: source, operation: .extractText))
    }

    func testALanguageAPersonChoseIsKeptWithTheTranslation() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Bonjour", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)

        coordinator.translate(source, from: Locale.Language(identifier: "fr-FR"), to: Locale.Language(identifier: "en"))
        try await startedTranslation(translator, 0).send(.started(info), .delta("Hello"), .finished(.completed))

        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        XCTAssertEqual(translator.request(0)?.source, Locale.Language(identifier: "fr-FR"))
        let saved = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(saved?.sourceLanguage, "fr")
        XCTAssertEqual(saved?.targetLanguage, "en")
    }

    func testTranslatingIntoAnotherLanguageReplacesTheTranslationUnderWay() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        coordinator.translate(source, to: Locale.Language(identifier: "ja"))
        let first = try await startedTranslation(translator, 0)
        first.send(.started(info), .delta("四半期"))

        coordinator.translate(source, to: Locale.Language(identifier: "zh-Hant"))
        let second = try await startedTranslation(translator, 1)

        await waitUntil("the first translation stops") { first.wasCancelled }
        second.send(.started(info), .delta("季度計劃"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let saved = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(saved?.text, "季度計劃")
        XCTAssertEqual(saved?.targetLanguage, "zh-Hant")
    }

    func testATranslationIntoAnotherLanguageThatFailsLeavesTheOneMadeBeforeAndSaysWhy() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        coordinator.translate(source, to: Locale.Language(identifier: "zh-Hans"))
        try await startedTranslation(translator, 0).send(.started(info), .delta("季度计划"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let made = try XCTUnwrap(coordinator.outcome(for: source, operation: .translate))
        let failure = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Japanese on this Mac, download both languages.")

        coordinator.translate(source, to: Locale.Language(identifier: "ja"))
        try await startedTranslation(translator, 1).end(throwing: failure)

        await waitUntil("the second translation failed") {
            coordinator.failure(for: source, operation: .translate) != nil
        }
        XCTAssertEqual(coordinator.failure(for: source, operation: .translate), failure)
        XCTAssertEqual(coordinator.outcome(for: source, operation: .translate), made, "The Chinese translation stays")
        let saved = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(saved?.text, "季度计划")
        XCTAssertEqual(saved?.targetLanguage, "zh-Hans")
    }

    func testATranslationIsMadeWhenAskedForOnlyIfNoneWasKept() async throws {
        let (controller, store) = try await makeStore()
        let kept = try await insertClip("Kept", into: controller)
        let fresh = try await insertClip("Fresh", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Gardé d'avant"]),
                                 for: DerivedTextRequest(source: kept, operation: .translate, targetLanguage: "fr"))
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)

        // A translation kept from before shows as it is, whatever language it is in.
        coordinator.translateUnlessMade(kept, to: Locale.Language(identifier: "ja"))
        coordinator.translateUnlessMade(fresh, to: Locale.Language(identifier: "de"))
        coordinator.translateUnlessMade(fresh, to: Locale.Language(identifier: "ja"))

        XCTAssertTrue(coordinator.isWaitingToStart(fresh, operation: .translate), "What was kept is read first")
        let engine = try await startedTranslation(translator, 0)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "ja"), "In the language asked last")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(1), "Once, and only for the item nothing was kept of")
        XCTAssertNil(coordinator.job(for: kept, operation: .translate))

        // Made in this session, it counts as made too.
        engine.send(.started(info), .delta("Frisch"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, fresh, .translate) }
        coordinator.translateUnlessMade(fresh, to: Locale.Language(identifier: "ja"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(1))
    }

    func testAStoppedTranslationShowsAsPartOfOneWhileItIsSaved() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        coordinator.translate(source, to: Locale.Language(identifier: "zh-Hans"))
        let engine = try await startedTranslation(translator, 0)
        engine.send(.started(info), .delta("季度"))
        await waitUntil("text arrives") { coordinator.job(for: source, operation: .translate)?.snapshot.hasText == true }
        let busy = try await occupyWriter(of: controller)

        coordinator.stop(source, operation: .translate)

        await waitUntil("the job ended") { coordinator.job(for: source, operation: .translate) == nil }
        guard case .saving("季度", _, let status)? = coordinator.outcome(for: source, operation: .translate) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: source, operation: .translate)))")
        }
        XCTAssertEqual(status, .stopped, "Part of a translation, not a whole one")
        try await busy.value
        await waitUntil("the part is saved") { hasSettled(coordinator, source, .translate) }
        let saved = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(saved?.status, .stopped)
    }

    func testAStoppedTranslationTheLibraryCouldNotKeepIsSaidToBePartOfOne() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Unwritable", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        coordinator.translate(source, to: Locale.Language(identifier: "zh-Hans"))
        let engine = try await startedTranslation(translator, 0)
        engine.send(.started(info), .delta("季度"))
        await waitUntil("text arrives") { coordinator.job(for: source, operation: .translate)?.snapshot.hasText == true }
        try await controller.close()

        coordinator.stop(source, operation: .translate)

        await waitUntil("the job ended") { hasSettled(coordinator, source, .translate) }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .translate),
                       .notSaved("季度", DerivedTextRequest(source: source, operation: .translate,
                                                           targetLanguage: "zh-Hans"), status: .stopped),
                       "Part of a translation, not a whole one")
    }

    func testAFailedTranslationSaysWhatItWasAskedFor() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        coordinator.translate(source, to: Locale.Language(identifier: "zh-Hans"))
        try await startedTranslation(translator, 0).send(.started(info), .delta("季度计划"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let failure = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Japanese on this Mac, download both languages.")

        coordinator.translate(source, to: Locale.Language(identifier: "ja"))
        try await startedTranslation(translator, 1).end(throwing: failure)

        await waitUntil("the translation failed") { coordinator.failure(for: source, operation: .translate) != nil }
        XCTAssertEqual(coordinator.failedRequest(for: source, operation: .translate)?.targetLanguage, "ja")
        XCTAssertNil(coordinator.failedRequest(for: source, operation: .extractText))
    }

    func testAClipWithoutTextEndsWithNoTextAndNothingIsKept() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Picture", into: controller)
        let coordinator = try await makeCoordinator(
            controller, store, ScriptedRecognizer(),
            translator: OnDeviceTranslationEngine(translator: FakePairTranslator()),
            text: { _ in throw PasteboardWriterError.noPlainText })

        coordinator.translate(source, to: Locale.Language(identifier: "ja"))

        await waitUntil("the translation ends") { hasSettled(coordinator, source, .translate) }
        XCTAssertEqual(coordinator.outcome(for: source, operation: .translate), .noText)
        let saved = try await store.result(for: source, operation: .translate)
        XCTAssertNil(saved)
    }

    // MARK: Translating the text in an image

    func testTranslatingAnImageRecognizesItsTextFirstThenTranslatesThatText() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)

        let recognition = try await startedSource(recognizer, 0)
        XCTAssertEqual(recognizer.layouts, [true], "In the layout asked for")
        XCTAssertNil(translator.request(0), "Not before the text is known")
        recognition.send(.started(info), .delta("Open daily"), .finished(.completed))
        let translation = try await startedTranslation(translator, 0)
        let text = try await XCTUnwrap(translator.request(0)).text()
        XCTAssertEqual(text, "Open daily", "The text recognized in the image")
        translation.send(.started(info), .delta("Ouvert tous les jours"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        // Both are kept beside the image.
        let recognized = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(recognized?.text, "Open daily")
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Ouvert tous les jours")
        XCTAssertEqual(translated?.targetLanguage, "fr")
    }

    func testAnImageTranslationLeftWithoutItsTextByTooManyRequestsSaysWhenTryingAgainMayHelp() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCoordinator(controller, store, recognizer, now: { clock.now })
        let source = try await insertClip("Poster", into: controller)
        let limited = GenerationError(kind: .rateLimited, message: "Too many requests. Try again in 30 seconds.",
                                      retryAfter: .seconds(30))

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        let recognition = try await startedSource(recognizer, 0)
        recognition.send(.started(info))
        recognition.end(throwing: limited)
        await waitUntil("the translation ended") { coordinator.outcome(for: source, operation: .translate) != nil }

        var stamped = limited
        stamped.notBefore = Date(timeIntervalSinceReferenceDate: 800_000_030)
        XCTAssertEqual(coordinator.outcome(for: source, operation: .translate), .failed(stamped))
    }

    func testAskingForTextUnlessMadeWaitsForTheProviderThatAskedToWait() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Busy", into: controller)
        let cloud = SendingImageTranslator()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCloudCoordinator(controller, store, ScriptedRecognizer(), now: { clock.now })
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        try await startedSource(cloud.recognizer, 0).end(throwing: tooManyRequests(waiting: 20))
        await waitUntil("the job failed") { hasSettled(coordinator, source) }
        XCTAssertNotNil(coordinator.waitingFailure(for: source, operation: .extractText, sendingTo: [.anthropic]))
        XCTAssertNil(coordinator.waitingFailure(for: source, operation: .extractText, sendingTo: [.openAI]))
        XCTAssertNil(coordinator.waitingFailure(for: source, operation: .extractText, sendingTo: []), "Nor this Mac")
        XCTAssertNil(coordinator.waitingFailure(for: source, operation: .translate, sendingTo: [.anthropic]),
                     "Only the task that failed waits")

        // As a column opens on the item again with the same model: it shows why, and nothing is sent.
        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true, using: cloud)

        XCTAssertFalse(coordinator.isWaitingToStart(source, operation: .extractText))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.recognizer.source(1))
        clock.now += 20
        XCTAssertNil(coordinator.waitingFailure(for: source, operation: .extractText, sendingTo: [.anthropic]),
                     "The time has come")
        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true, using: cloud)
        _ = try await startedSource(cloud.recognizer, 1)
    }

    func testAskingForTextUnlessMadeOnThisMacDoesntWaitForAProvider() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Busy", into: controller)
        let recognizer = ScriptedRecognizer()
        let cloud = SendingImageTranslator()
        let coordinator = try await makeCloudCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        try await startedSource(cloud.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the job failed") { hasSettled(coordinator, source) }

        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true)

        _ = try await started(recognizer, 0)
    }

    func testTranslatingAnImageWhoseTextWaitsReadsItAgainOnlyWhereNothingWaits() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCloudCoordinator(controller, store, recognizer, translator: translator,
                                                         now: { clock.now })
        let source = try await insertClip("Poster", into: controller)
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        let limited = tooManyRequests(waiting: 30)
        try await startedSource(cloud.recognizer, 0).end(throwing: limited)
        await waitUntil("the recognition failed") { hasSettled(coordinator, source) }

        // Read by the model that turned reading it away, the image isn't read again: the translation ends as reading
        // it did.
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             recognizingWith: cloud)

        await waitUntil("the translation ended") { coordinator.outcome(for: source, operation: .translate) != nil }
        // Without the wait the provider asked for then, which has gone on since.
        var stamped = limited
        stamped.notBefore = Date(timeIntervalSinceReferenceDate: 800_000_030)
        stamped.message = "Too many requests."
        XCTAssertEqual(coordinator.outcome(for: source, operation: .translate), .failed(stamped))
        XCTAssertNil(cloud.recognizer.source(1))
        XCTAssertNil(translator.request(0))
        // Read on this Mac, it is read here.
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        _ = try await started(recognizer, 0)
    }

    func testAnImagesReaderWaitHoldsItsTranslationOnlyWhileItsTextIsYetToBeRead() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let cloud = SendingImageTranslator()
        let model = CatalogModel(provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna", outputLimit: 8_192)
        let luna = SendingImageTranslator(readsImages: false, model: model)
        let lunaReading = SendingImageTranslator(readsImages: true, model: model)
        let coordinator = try await makeCloudCoordinator(controller, store, recognizer)
        let source = try await insertClip("Poster", into: controller)
        let french = Locale.Language(identifier: "fr")
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        try await startedSource(cloud.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the recognition failed") { hasSettled(coordinator, source) }

        // Unread, the image's translation waits for Claude, which is to read it, or read it and translate in one
        // request; not where another model reads and translates it in one request, nor where this Mac reads it.
        XCTAssertNotNil(coordinator.waitingFailure(translatingImage: source, into: french, recognizingWith: cloud,
                                                   translatingWith: luna))
        XCTAssertNotNil(coordinator.waitingFailure(translatingImage: source, into: french, recognizingWith: cloud,
                                                   translatingWith: cloud))
        XCTAssertNil(coordinator.waitingFailure(translatingImage: source, into: french, recognizingWith: cloud,
                                                translatingWith: lunaReading))
        XCTAssertNil(coordinator.waitingFailure(translatingImage: source, into: french, recognizingWith: nil,
                                                translatingWith: luna))
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Open daily"), .finished(.completed))
        await waitUntil("this Mac read it") {
            if case .failed? = coordinator.outcome(for: source, operation: .extractText) { false } else {
                hasSettled(coordinator, source)
            }
        }

        // Its text known, only the translator is sent anything.
        XCTAssertNil(coordinator.waitingFailure(translatingImage: source, into: french, recognizingWith: cloud,
                                                translatingWith: cloud))
        // So Claude's translation turned away holds Claude's, into that language, and not one by another provider.
        coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true, recognizingWith: cloud,
                                             translatingWith: cloud)
        try await startedTranslation(cloud.text, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the translation failed") { hasSettled(coordinator, source, .translate) }
        XCTAssertNotNil(coordinator.waitingFailure(translatingImage: source, into: french, recognizingWith: cloud,
                                                   translatingWith: cloud))
        XCTAssertNil(coordinator.waitingFailure(translatingImage: source, into: Locale.Language(identifier: "de"),
                                                recognizingWith: cloud, translatingWith: cloud))
        coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true, recognizingWith: cloud,
                                             translatingWith: cloud)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(1), "As a column opening asks for it, nothing is sent")
        coordinator.translateImageUnlessMade(source, to: french, keepingLineBreaks: true, recognizingWith: cloud,
                                             translatingWith: luna)
        _ = try await startedTranslation(luna.text, 0)
    }

    func testAWaitOutlastsWhatAnotherEngineEndsWithMeanwhile() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Busy", into: controller)
        let recognizer = ScriptedRecognizer()
        let cloud = SendingImageTranslator()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCloudCoordinator(controller, store, recognizer, now: { clock.now })
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        try await startedSource(cloud.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the model's request failed") { hasSettled(coordinator, source) }

        // This Mac fails meanwhile, then reads the text: the item shows each in turn, and the model still waits.
        let failure = GenerationError(kind: .engineUnavailable, message: "Synthetic failure.")
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).end(throwing: failure)
        await waitUntil("this Mac failed") { coordinator.outcome(for: source, operation: .extractText) == .failed(failure) }
        XCTAssertNotNil(coordinator.waitingFailure(for: source, operation: .extractText, sendingTo: [.anthropic]))
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 1).send(.started(info), .delta("Open daily"), .finished(.completed))
        await waitUntil("this Mac read it") {
            if case .failed? = coordinator.outcome(for: source, operation: .extractText) { false } else {
                hasSettled(coordinator, source)
            }
        }

        let wait = try XCTUnwrap(coordinator.waitingFailure(for: source, operation: .extractText,
                                                            sendingTo: [.anthropic]))
        XCTAssertEqual(wait.notBefore, Date(timeIntervalSinceReferenceDate: 800_000_600))
        XCTAssertTrue(coordinator.hasWaits(for: source, operation: .extractText))
        XCTAssertFalse(coordinator.hasWaits(for: source, operation: .translate))
        // A clock set back doesn't hold it longer than a provider may ask to wait.
        clock.now -= 2 * 86_400
        XCTAssertNil(coordinator.waitingFailure(for: source, operation: .extractText, sendingTo: [.anthropic]))
        clock.now += 2 * 86_400 + 600
        XCTAssertNil(coordinator.waitingFailure(for: source, operation: .extractText, sendingTo: [.anthropic]))
        XCTAssertFalse(coordinator.hasWaits(for: source, operation: .extractText))
    }

    func testAPersonsRequestToAProviderThatWaitsEndsAtOnceUnsentAndSaysWhy() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Poster", into: controller)
        let recognizer = ScriptedRecognizer()
        let cloud = SendingImageTranslator()
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let coordinator = try await makeCloudCoordinator(controller, store, recognizer, now: { clock.now })
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        try await startedSource(cloud.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the model's request failed") { hasSettled(coordinator, source) }
        // This Mac finds no text meanwhile.
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .finished(.completed))
        await waitUntil("this Mac found none") { coordinator.outcome(for: source, operation: .extractText) == .noText }

        // Asked of the model again, however it is asked for, nothing is sent: beside what was made, the item says why
        // and when trying again may help, without the wait the provider asked for then.
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)

        let failure = try XCTUnwrap(coordinator.failure(for: source, operation: .extractText))
        XCTAssertEqual(failure.kind, .rateLimited)
        XCTAssertEqual(failure.message, "Too many requests.")
        XCTAssertEqual(failure.notBefore, Date(timeIntervalSinceReferenceDate: 800_000_600))
        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .noText)
        // Asked again while it says so, nothing changes.
        let ending = coordinator.latestEnding(for: source, operation: .extractText)
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        XCTAssertEqual(coordinator.latestEnding(for: source, operation: .extractText), ending)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.recognizer.source(1))
        clock.now += 600
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        _ = try await startedSource(cloud.recognizer, 1)
    }

    func testATranslationToAProviderThatWaitsEndsAtOnceUnsentInThatLanguageOnly() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let recognizer = ScriptedRecognizer()
        let cloud = SendingImageTranslator()
        let coordinator = try await makeCloudCoordinator(controller, store, recognizer)
        let (french, german) = (Locale.Language(identifier: "fr"), Locale.Language(identifier: "de"))
        coordinator.translate(source, to: french, using: cloud)
        try await startedTranslation(cloud.text, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the translation failed") { hasSettled(coordinator, source, .translate) }
        coordinator.translate(source, to: german, using: cloud)
        try await startedTranslation(cloud.text, 1).end(throwing: GenerationError(kind: .overloaded,
                                                                                   message: "Claude is busy."))
        await waitUntil("German failed otherwise") {
            if case .failed(let error)? = coordinator.outcome(for: source, operation: .translate) {
                error.kind == .overloaded
            } else { false }
        }

        // French again, as Try Again asks for it: nothing is sent, and the item says why.
        coordinator.translate(source, to: french, using: cloud)

        guard case .failed(let failure)? = coordinator.outcome(for: source, operation: .translate) else {
            return XCTFail("It says why")
        }
        XCTAssertEqual(failure.kind, .rateLimited)
        XCTAssertNotNil(failure.notBefore)
        XCTAssertEqual(coordinator.failedRequest(for: source, operation: .translate)?.targetLanguage, "fr")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(2))
        // An image's translation into French by that model is neither read here nor sent, its text yet to be read.
        let image = try await insertClip("Poster", into: controller)
        coordinator.translateText(inImage: image, to: french, keepingLineBreaks: true, recognizingWith: cloud,
                                  translatingWith: cloud)
        try await startedImageTranslation(cloud, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the image's translation failed") { hasSettled(coordinator, image, .translate) }
        coordinator.translateText(inImage: image, to: french, keepingLineBreaks: true, translatingWith: cloud)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(recognizer.source(0), "Not read on this Mac either")
        XCTAssertNil(cloud.imageRequest(1))
        XCTAssertNil(cloud.text.request(2))
    }

    func testOpeningOnARequestThatWaitsSaysWhyWhereAnotherFailureShows() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Busy", into: controller)
        let recognizer = ScriptedRecognizer()
        let cloud = SendingImageTranslator()
        let coordinator = try await makeCloudCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        try await startedSource(cloud.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the model's request failed") { hasSettled(coordinator, source) }
        let failure = GenerationError(kind: .engineUnavailable, message: "Synthetic failure.")
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).end(throwing: failure)
        await waitUntil("this Mac failed") { coordinator.outcome(for: source, operation: .extractText) == .failed(failure) }

        // As a column opening asks for it with the model: nothing is sent, and the item says why.
        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true, using: cloud)

        guard case .failed(let shown)? = coordinator.outcome(for: source, operation: .extractText) else {
            return XCTFail("It says why")
        }
        XCTAssertEqual(shown.kind, .rateLimited)
        XCTAssertEqual(shown.message, "Too many requests.")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.recognizer.source(1))
    }

    func testARequestThatWaitsLeavesAnImagesTranslationUnderWay() async throws {
        let (controller, store) = try await makeStore()
        let cloud = SendingImageTranslator()
        let luna = SendingImageTranslator(readsImages: true, model: CatalogModel(
            provider: .openAI, id: "gpt-6-luna", displayName: "GPT-6 Luna", outputLimit: 8_192))
        let coordinator = try await makeCloudCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let french = Locale.Language(identifier: "fr")
        coordinator.translateText(inImage: source, to: french, keepingLineBreaks: true, recognizingWith: cloud,
                                  translatingWith: cloud)
        try await startedImageTranslation(cloud, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("Claude turned it away") { hasSettled(coordinator, source, .translate) }
        // Another model reads it and translates it in one request.
        coordinator.translateText(inImage: source, to: french, keepingLineBreaks: true, recognizingWith: luna,
                                  translatingWith: luna)
        let reading = try await startedImageTranslation(luna, 0)

        // Asked of Claude meanwhile, nothing is sent, and the request under way goes on as it is: its translation is
        // the image's.
        coordinator.translateText(inImage: source, to: french, keepingLineBreaks: true, recognizingWith: cloud,
                                  translatingWith: cloud)
        reading.send(.started(cloudInfo), .delta(tagged("Open daily", "Ouvert tous les jours")), .finished(.completed))

        await waitUntil("the translation is made") {
            if case .failed? = coordinator.outcome(for: source, operation: .translate) { false } else {
                hasSettled(coordinator, source, .translate)
            }
        }
        XCTAssertNil(cloud.imageRequest(1))
    }

    func testARequestThatWaitsLeavesAJobUnderWayOnThisMac() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let coordinator = try await makeCloudCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let french = Locale.Language(identifier: "fr")
        coordinator.translate(source, to: french, using: cloud)
        try await startedTranslation(cloud.text, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("Claude turned it away") { hasSettled(coordinator, source, .translate) }
        let failure = GenerationError(kind: .engineUnavailable, message: "Synthetic failure.")
        coordinator.translate(source, to: french)
        try await startedTranslation(translator, 0).end(throwing: failure)
        await waitUntil("this Mac failed") { coordinator.outcome(for: source, operation: .translate) == .failed(failure) }
        coordinator.translate(source, to: french)
        let underWay = try await startedTranslation(translator, 1)

        // Asked of Claude meanwhile: nothing is sent, and this Mac's translation goes on.
        coordinator.translate(source, to: french, using: cloud)
        underWay.send(.started(info), .delta("Plan trimestriel"), .finished(.completed))

        await waitUntil("this Mac's translation is made") {
            if case .failed? = coordinator.outcome(for: source, operation: .translate) { false } else {
                hasSettled(coordinator, source, .translate)
            }
        }
        XCTAssertNil(cloud.text.request(1))
    }

    func testForgettingSavedResultsLeavesWhatIsUnderWayAndFailures() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let read = try await insertClip("Read", into: controller)
        let none = try await insertClip("None", into: controller)
        let failed = try await insertClip("Failed", into: controller)
        let underWay = try await insertClip("Under way", into: controller)
        coordinator.extractText(from: read, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Open daily"), .finished(.completed))
        coordinator.extractText(from: none, keepingLineBreaks: true)
        try await started(recognizer, 1).send(.started(info), .finished(.completed))
        let failure = GenerationError(kind: .engineUnavailable, message: "Synthetic failure.")
        coordinator.translate(failed, to: Locale.Language(identifier: "fr"))
        try await startedTranslation(translator, 0).end(throwing: failure)
        coordinator.extractText(from: underWay, keepingLineBreaks: true)
        let job = try await started(recognizer, 2)
        await waitUntil("each has ended") {
            if case .saved? = coordinator.outcome(for: read, operation: .extractText),
               coordinator.outcome(for: none, operation: .extractText) == .noText {
                coordinator.outcome(for: failed, operation: .translate) == .failed(failure)
            } else { false }
        }
        _ = try await store.removeAll()

        coordinator.forgetSavedResults()

        XCTAssertNil(coordinator.outcome(for: read, operation: .extractText))
        XCTAssertNil(coordinator.outcome(for: none, operation: .extractText))
        XCTAssertEqual(coordinator.outcome(for: failed, operation: .translate), .failed(failure),
                       "A failure isn't a result")
        XCTAssertEqual(coordinator.clearedResults, 1)
        // What is under way goes on, and what it makes shows.
        job.send(.started(info), .delta("Still reading"), .finished(.completed))
        await waitUntil("it is saved") {
            if case .saved? = coordinator.outcome(for: underWay, operation: .extractText) { true } else { false }
        }
        // Asked for unless made, an item forgotten is read again.
        coordinator.extractTextUnlessMade(from: read, keepingLineBreaks: true)
        _ = try await started(recognizer, 3)
    }

    func testForgettingSavedResultsLeavesSavesUnderWayAndAFailureBesideWhatWasMade() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let saving = try await insertClip("Saving", into: controller)
        let none = try await insertClip("None", into: controller)
        let failedAgain = try await insertClip("Failed again", into: controller)
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: failedAgain, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Open daily"), .finished(.completed))
        await waitUntil("the text is saved") {
            if case .saved? = coordinator.outcome(for: failedAgain, operation: .extractText) { true } else { false }
        }
        let failure = GenerationError(kind: .engineUnavailable, message: "Synthetic failure.")
        coordinator.extractText(from: failedAgain, keepingLineBreaks: true)
        try await started(recognizer, 1).end(throwing: failure)
        await waitUntil("it failed beside the text") {
            coordinator.failure(for: failedAgain, operation: .extractText) == failure
        }
        // Text, and that an image has none, whose saves wait for the store.
        let busy = try await occupyWriter(of: controller, for: 2)
        coordinator.extractText(from: saving, keepingLineBreaks: true)
        try await started(recognizer, 2).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        coordinator.extractText(from: none, keepingLineBreaks: true)
        try await started(recognizer, 3).send(.started(info), .finished(.completed))
        await waitUntil("both wait for the store") {
            if case .saving? = coordinator.outcome(for: saving, operation: .extractText) {
                coordinator.outcome(for: none, operation: .extractText) == .noText
            } else { false }
        }

        coordinator.forgetSavedResults()

        // The failure shows on its own; what waits for the store lands and shows.
        XCTAssertEqual(coordinator.outcome(for: failedAgain, operation: .extractText), .failed(failure))
        XCTAssertEqual(coordinator.outcome(for: none, operation: .extractText), .noText)
        try await busy.value
        await waitUntil("the text is saved") {
            if case .saved? = coordinator.outcome(for: saving, operation: .extractText) { true } else { false }
        }
        XCTAssertEqual(coordinator.outcome(for: none, operation: .extractText), .noText)
    }

    func testForgettingSavedResultsBringsBackNoFailureALaterEndingHid() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, source) }
        let failure = GenerationError(kind: .engineUnavailable, message: "Synthetic failure.")
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 1).end(throwing: failure)
        await waitUntil("it failed beside the text") {
            coordinator.failure(for: source, operation: .extractText) == failure
        }
        // Asked again and stopped: the failure is no longer how the latest job ended, and doesn't show.
        coordinator.extractText(from: source, keepingLineBreaks: false)
        _ = try await started(recognizer, 2)
        coordinator.stop(source, operation: .extractText)
        await waitUntil("the third job ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertNil(coordinator.failure(for: source, operation: .extractText))

        coordinator.forgetSavedResults()

        XCTAssertNil(coordinator.outcome(for: source, operation: .extractText),
                     "Nothing made is left, and the failure the stopped job hid doesn't show on its own")
    }

    func testForgettingSavedResultsLeavesASaveTheStoreRefusesNothingToBringBack() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Receipt", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .delta("Total 12.80"), .finished(.completed))
        await waitUntil("the first result is saved") { hasSettled(coordinator, source) }
        coordinator.extractText(from: source, keepingLineBreaks: false)
        let second = try await started(recognizer, 1)
        // Meanwhile the item goes, so the store won't take what the second job makes once it may write.
        let identity = try await controller.identity()
        let permit = try await StoreSafetyGate(controller: controller).permit(.maintenance)
        _ = try await LifecycleService(controller: controller).remove(ref: source, at: Date(), expecting: identity,
                                                                      permit: permit)
        let busy = try await occupyWriter(of: controller, for: 2)
        second.send(.started(info), .delta("Total 12.80 EUR"), .finished(.completed))
        await waitUntil("its text waits for the store") {
            if case .saving? = coordinator.outcome(for: source, operation: .extractText) { true } else { false }
        }

        coordinator.forgetSavedResults()
        try await busy.value
        await waitUntil("the store refused it") {
            if case .saving? = coordinator.outcome(for: source, operation: .extractText) { false } else { true }
        }

        XCTAssertEqual(coordinator.outcome(for: source, operation: .extractText), .failed(.contentUnavailable),
                       "The refused save says why on its own, without the text that was cleared")
    }

    func testATranslationTurnedAwayWaitsOnlyInItsOwnLanguage() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Quarterly plan", into: controller)
        let cloud = SendingImageTranslator()
        let coordinator = try await makeCloudCoordinator(controller, store, ScriptedRecognizer())
        let (french, german) = (Locale.Language(identifier: "fr"), Locale.Language(identifier: "de"))
        coordinator.translate(source, to: french, using: cloud)
        try await startedTranslation(cloud.text, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the translation failed") { hasSettled(coordinator, source, .translate) }
        XCTAssertNotNil(coordinator.waitingFailure(for: source, operation: .translate, sendingTo: [.anthropic],
                                                   into: french))
        XCTAssertNotNil(coordinator.waitingFailure(for: source, operation: .translate, sendingTo: [.anthropic]),
                        "Into any language")
        XCTAssertNil(coordinator.waitingFailure(for: source, operation: .translate, sendingTo: [.anthropic],
                                                into: german))

        // Asked for unless made, as a column opening asks for it, French is sent nothing; German, a new request, goes.
        coordinator.translateUnlessMade(source, to: french, using: cloud)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(1))
        coordinator.translateUnlessMade(source, to: german, using: cloud)
        _ = try await startedTranslation(cloud.text, 1)
    }

    func testTranslatingAnImageInOneRequestToAnotherProviderGoesWhileItsReaderWaits() async throws {
        let (controller, store) = try await makeStore()
        let cloud = SendingImageTranslator()
        let luna = SendingImageTranslator(readsImages: true,
                                          model: CatalogModel(provider: .openAI, id: "gpt-6-luna",
                                                              displayName: "GPT-6 Luna", outputLimit: 8_192))
        let coordinator = try await makeCloudCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        coordinator.extractText(from: source, keepingLineBreaks: true, using: cloud)
        try await startedSource(cloud.recognizer, 0).end(throwing: tooManyRequests(waiting: 600))
        await waitUntil("the recognition failed") { hasSettled(coordinator, source) }

        // Read and translated in one request to the other provider, nothing waits for the one that turned reading away.
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             recognizingWith: cloud, translatingWith: luna)

        _ = try await startedImageTranslation(luna, 0)
        XCTAssertNil(cloud.recognizer.source(1))
    }

    func testTextRecognizedBeforeIsTranslatedWithoutRecognizingAgain() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Poster", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Kept text"]),
                                 for: DerivedTextRequest(source: source, operation: .extractText,
                                                         keepsLineBreaks: true))
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: false)

        _ = try await startedTranslation(translator, 0)
        let text = try await XCTUnwrap(translator.request(0)).text()
        XCTAssertEqual(text, "Kept text")
        XCTAssertNil(recognizer.source(0), "The text kept from before, in whatever layout it is in")
    }

    func testAnImageWithNoTextHasNothingToTranslate() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Blank", into: controller)

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        try await startedSource(recognizer, 0).send(.started(info), .finished(.completed))

        await waitUntil("the translation says there is nothing to translate") {
            coordinator.outcome(for: source, operation: .translate) == .noText
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(0), "Nothing to translate")
    }

    func testARecognitionThatFailsLeavesNoTranslationAndSaysWhy() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        try await startedSource(recognizer, 0).end(throwing: failure)

        await waitUntil("the translation says why") {
            coordinator.outcome(for: source, operation: .translate) == .failed(failure)
        }
        XCTAssertNil(translator.request(0))
    }

    func testStoppingWhileTheTextIsRecognizedStartsNoTranslation() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        let recognition = try await startedSource(recognizer, 0)
        recognition.send(.started(info))
        coordinator.stop(source, operation: .translate)

        await waitUntil("the recognition is stopped") { recognition.wasCancelled }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(0), "No translation follows a stopped recognition")
        XCTAssertNil(coordinator.job(for: source, operation: .extractText))
    }

    func testATranslationAskedForWhileTheTextIsRecognizedFollowsThatRecognition() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)

        coordinator.extractText(from: source, keepingLineBreaks: false)
        let recognition = try await startedSource(recognizer, 0)
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(recognizer.source(1), "The recognition under way is the one translated")
        recognition.send(.started(info), .delta("Open daily"), .finished(.completed))

        _ = try await startedTranslation(translator, 0)
        let text = try await XCTUnwrap(translator.request(0)).text()
        XCTAssertEqual(text, "Open daily")
    }

    func testATranslationWaitingForTheTextFollowsTheRecognitionThatReplacesTheOneItWaitedFor() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        _ = try await startedSource(recognizer, 0)

        // Recognized again in the other layout, as Keep Line Breaks does.
        coordinator.extractText(from: source, keepingLineBreaks: false)
        try await startedSource(recognizer, 1).send(.started(info), .delta("Open daily"), .finished(.completed))

        _ = try await startedTranslation(translator, 0)
        let request = try XCTUnwrap(translator.request(0))
        let text = try await request.text()
        XCTAssertEqual(text, "Open daily", "The text of the recognition that ended")
    }

    func testStoppingTheRecognitionATranslationWaitsForStartsNoTranslation() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        let recognition = try await startedSource(recognizer, 0)
        XCTAssertNotNil(coordinator.translationWaitingForText(source))

        // Stopped where the text is shown, as ⌘. does in its column.
        coordinator.stop(source, operation: .extractText)

        await waitUntil("the recognition is stopped") { recognition.wasCancelled }
        await waitUntil("no translation waits") { coordinator.translationWaitingForText(source) == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(0))
    }

    func testStoppingATranslationOfAnImageBeforeItsTextIsReadStartsNothing() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)
        XCTAssertTrue(coordinator.isWaitingToStart(source, operation: .translate), "What was kept is read first")
        coordinator.stop(source, operation: .translate)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(0), "Nothing is recognized")
        XCTAssertNil(translator.request(0), "Nothing is translated")
        XCTAssertNil(coordinator.translationWaitingForText(source))
    }

    // MARK: Languages to translate into

    func testTheLanguagesToTranslateIntoSayWhatEachNeedsFromTheTextsLanguage() async throws {
        let (controller, store) = try await makeStore()
        let translator = ScriptedTranslator()
        // Translation names languages with their regions, and English in two, which are downloaded apart.
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP", "en-GB", "fr-FR", "ja-JP"],
                          statuses: [("en", "ja-JP", .needsDownload), ("en", "fr-FR", .unsupported)])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)

        let fromEnglish = await coordinator.translationLanguages(from: Locale.Language(identifier: "en"))

        // Each language in each of its regions, once, asked about as Translation names it.
        XCTAssertEqual(fromEnglish.map(\.language),
                       ["en-US", "zh-Hans-CN", "ja-JP", "en-GB", "fr-FR"].map(Locale.Language.init(identifier:)))
        XCTAssertEqual(fromEnglish.map(\.status), [nil, .installed, .needsDownload, nil, .unsupported],
                       "Nothing is said of the text's own language, in either region")
        // Without the text's language, what each needs isn't known.
        let unknown = await coordinator.translationLanguages(from: nil)
        XCTAssertEqual(unknown.count, 5)
        XCTAssertEqual(unknown.map(\.status), [nil, nil, nil, nil, nil])
        // A text in a language this Mac doesn't translate from can be translated into none.
        let fromSwedish = await coordinator.translationLanguages(from: Locale.Language(identifier: "sv"))
        XCTAssertEqual(fromSwedish.map(\.status), Array(repeating: .unsupported, count: 5))
    }

    func testTheLanguageOfATextIsTheOneMostOfItIsIn() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())

        let inEnglish = await coordinator.language(
            of: "The quarterly report is ready for review, and the team will meet on Thursday to discuss it.")
        XCTAssertEqual(inEnglish?.translationCode, "en")
        let mostlyChinese = await coordinator.language(
            of: "季度报告已经准备好了，团队将在星期四开会讨论预算和下一步的计划。\n\nThe budget is attached.")
        XCTAssertEqual(mostlyChinese?.translationCode, "zh-Hans", "The language most of it is in")
        let ofCode = await coordinator.language(of: "let total = items.reduce(0) { $0 + $1.price }\nprint(total)")
        XCTAssertNil(ofCode, "Code is in no language to tell")
        let ofNothing = await coordinator.language(of: "")
        XCTAssertNil(ofNothing)
        // A reader that stopped waiting is told nothing.
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await coordinator.language(
                of: "The quarterly report is ready for review, and the team will meet on Thursday to discuss it.")
        }
        let toldNothing = await stopped.value
        XCTAssertNil(toldNothing)
    }

    func testTheTextRecognizedInAnImageIsKnownOnceItIsRecognized() async throws {
        let (controller, store) = try await makeStore()
        let sign = try await insertClip("Sign", into: controller)
        let blank = try await insertClip("Blank", into: controller)
        let kept = try await insertClip("Poster", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info, texts: [.main: "Kept"]),
                                 for: DerivedTextRequest(source: kept, operation: .extractText, keepsLineBreaks: true))
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        XCTAssertNil(coordinator.recognizedText(in: sign), "Nothing was recognized yet")

        coordinator.extractText(from: sign, keepingLineBreaks: true)
        let recognition = try await startedSource(recognizer, 0)
        recognition.send(.started(info), .delta("Open daily"))
        XCTAssertNil(coordinator.recognizedText(in: sign), "Not while it is recognized")
        recognition.send(.finished(.completed))
        await waitUntil("the text is recognized") { hasSettled(coordinator, sign) }

        XCTAssertEqual(coordinator.recognizedText(in: sign), "Open daily")
        coordinator.extractText(from: blank, keepingLineBreaks: true)
        try await startedSource(recognizer, 1).send(.started(info), .finished(.completed))
        await waitUntil("no text is found") { hasSettled(coordinator, blank) }
        XCTAssertNil(coordinator.recognizedText(in: blank), "None was found")
        XCTAssertNil(coordinator.recognizedText(in: kept), "What the library kept is read apart, with the preview")
    }

    // MARK: Translating automatically

    nonisolated private static let french = "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."

    func testNewTextInAnotherLanguageIsTranslatedInTheBackgroundBehindWhatThePersonAskedFor() async throws {
        let (controller, store) = try await makeStore()
        let asked = try await insertClip("Asked", into: controller)
        let new = try await insertClip("New", into: controller)
        let later = try await insertClip("Later", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        let target = Locale.Language(identifier: "zh-Hans-CN")
        coordinator.translate(asked, to: target)
        let first = try await startedTranslation(translator, 0)

        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")
        await waitUntil("the background translation waits") { coordinator.job(for: new, operation: .translate) != nil }
        XCTAssertEqual(coordinator.job(for: new, operation: .translate)?.priority, .automatic)
        coordinator.translate(later, to: target)

        // What the person asks for after it goes ahead of it. Each request is made as its job is queued: the one in
        // the background first, then the later one.
        first.send(.started(info), .delta("报告"), .finished(.completed))
        let second = try await startedTranslation(translator, 2)
        XCTAssertEqual(coordinator.job(for: later, operation: .translate)?.hasStarted, true)
        XCTAssertEqual(coordinator.job(for: new, operation: .translate)?.hasStarted, false)
        second.send(.started(info), .delta("报告"), .finished(.completed))
        let third = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, target, "Into the language translations are made in")
        let text = try await translator.request(1)?.text()
        XCTAssertEqual(text, Self.french)
        // Made, it is kept as any translation is.
        third.send(.started(info), .delta("季度报告将于周五提交。"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, new, .translate) }
        let saved = try await store.result(for: new, operation: .translate)
        XCTAssertEqual(saved?.text, "季度报告将于周五提交。")
        XCTAssertEqual(saved?.targetLanguage, "zh-Hans")
    }

    func testAutomaticTranslationPassesOverTextItShouldntTranslate() async throws {
        let (controller, store) = try await makeStore()
        let texts: [(String, String)] = [
            ("in the target language", "季度报告将于周五提交，财务部门需要在中午之前拿到所有的数字和表格。"),
            ("code", "let total = items.map { $0.price }.reduce(0, +)\nprint(total)"),
            ("too short", "Bonjour"),
            ("too long", String(repeating: "Le rapport trimestriel est attendu vendredi. ", count: 120)),
            ("not downloaded", "Der Quartalsbericht ist am Freitag fällig, mit allen endgültigen Zahlen jedes Teams."),
            ("French", Self.french),
        ]
        var refs: [String: ContentRef] = [:]
        for (name, _) in texts { refs[name] = try await insertClip(name, into: controller) }
        let bodies = Dictionary(uniqueKeysWithValues: texts.map { (refs[$0.0]!, $0.1) })
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "de-DE", "zh-Hans-CN"],
                          statuses: [("de", "zh-Hans-CN", .needsDownload)])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { bodies[$0] ?? "" })

        for (name, _) in texts { coordinator.translateAutomatically(try XCTUnwrap(refs[name]), fixed: nil, lastUsed: "zh-Hans") }

        // Only text in another language, of no more than 5,000 characters, that this Mac translates from without a
        // download.
        _ = try await startedTranslation(translator, 0)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(1))
        for (name, _) in texts where name != "French" {
            XCTAssertNil(coordinator.job(for: try XCTUnwrap(refs[name]), operation: .translate), name)
        }
        XCTAssertNotNil(coordinator.job(for: try XCTUnwrap(refs["French"]), operation: .translate))
    }

    func testAnAutomaticTranslationThatFailsSaysNothingAndKeepsNothing() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })

        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")
        try await startedTranslation(translator, 0).end(throwing: GenerationError(
            kind: .languageNotDownloaded, message: "To translate from French to Chinese on this Mac, download both languages."))

        await waitUntil("the job ends") { coordinator.job(for: new, operation: .translate) == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(coordinator.outcome(for: new, operation: .translate), "Nobody asked, so nothing is said")
        XCTAssertNil(coordinator.failure(for: new, operation: .translate))
        let saved = try await store.result(for: new, operation: .translate)
        XCTAssertNil(saved)
    }

    func testATranslationThePersonAsksForGoesAheadOfTheSameOneWaitingInTheBackground() async throws {
        let (controller, store) = try await makeStore()
        let asked = try await insertClip("Asked", into: controller)
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        let target = Locale.Language(identifier: "zh-Hans-CN")
        coordinator.translate(asked, to: target)
        let first = try await startedTranslation(translator, 0)
        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")
        await waitUntil("the background translation waits") { coordinator.job(for: new, operation: .translate) != nil }

        // Asked for by the person, as ⌘T asks, it is the person's: shown, and ahead of anything in the background.
        coordinator.translateUnlessMade(new, to: target)

        await waitUntil("it is the person's") { coordinator.job(for: new, operation: .translate)?.priority == .user }
        first.send(.started(info), .delta("报告"), .finished(.completed))
        // The person's request, made after the one in the background, is the one that runs, once.
        _ = try await startedTranslation(translator, 2)
        XCTAssertEqual(coordinator.job(for: new, operation: .translate)?.hasStarted, true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(3), "Once")
    }

    func testAutomaticTranslationNeverReplacesWhatThePersonAskedForOrWhatWasMadeOrKept() async throws {
        let (controller, store) = try await makeStore()
        let asked = try await insertClip("Asked", into: controller)
        let kept = try await insertClip("Kept", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Rapport gardé"]),
                                 for: DerivedTextRequest(source: kept, operation: .translate, targetLanguage: "ja"))
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        let job = try XCTUnwrap(coordinator.translate(asked, to: Locale.Language(identifier: "ja")))
        let engine = try await startedTranslation(translator, 0)

        coordinator.translateAutomatically(asked, fixed: nil, lastUsed: "zh-Hans")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(coordinator.job(for: asked, operation: .translate) === job)
        // Nor, once made, is it made again.
        engine.send(.started(info), .delta("四半期報告"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, asked, .translate) }
        coordinator.translateAutomatically(asked, fixed: nil, lastUsed: "zh-Hans")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(1))
        // Nor is one kept from before, in whatever language it is in.
        coordinator.translateAutomatically(kept, fixed: nil, lastUsed: "zh-Hans")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(1))
        XCTAssertNil(coordinator.job(for: kept, operation: .translate))
    }

    func testABackgroundTranslationGivesWayToWhatThePersonAsksForAndIsAskedAgainAfter() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")
        let background = try await startedTranslation(translator, 0)

        // What the person asks for doesn't wait for it: it stops, and the person's runs.
        coordinator.translate(asked, to: Locale.Language(identifier: "zh-Hans-CN"))

        let personal = try await startedTranslation(translator, 1)
        XCTAssertTrue(background.wasCancelled)
        XCTAssertEqual(coordinator.job(for: asked, operation: .translate)?.hasStarted, true)
        // It is asked for again, behind it, and nothing is said of it meanwhile.
        await waitUntil("it waits again") { coordinator.job(for: new, operation: .translate)?.priority == .automatic }
        XCTAssertNil(coordinator.outcome(for: new, operation: .translate))
        personal.send(.started(info), .delta("报告"), .finished(.completed))
        let again = try await startedTranslation(translator, 2)
        let text = try await translator.request(2)?.text()
        XCTAssertEqual(text, Self.french)
        again.send(.started(info), .delta("季度报告将于周五提交。"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, new, .translate) }
        let saved = try await store.result(for: new, operation: .translate)
        XCTAssertEqual(saved?.text, "季度报告将于周五提交。")
    }

    func testWhatThePersonAsksForWhileABackgroundTranslationIsCheckedComesFirst() async throws {
        let (controller, store) = try await makeStore()
        let translated = try await insertClip("Translated", into: controller)
        let shown = try await insertClip("Shown", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        let target = Locale.Language(identifier: "zh-Hans-CN")
        translator.holdStatuses()
        coordinator.translateAutomatically(translated, fixed: nil, lastUsed: "zh-Hans")
        coordinator.translateAutomatically(shown, fixed: nil, lastUsed: "zh-Hans")
        await waitUntil("both are checked") { translator.waitingForStatus == 2 }

        // Meanwhile the person translates one, and asks to see the other's translation, as ⌘T does.
        let job = try XCTUnwrap(coordinator.translate(translated, to: target))
        coordinator.translateUnlessMade(shown, to: target)
        await waitUntil("the person's is asked for") { coordinator.job(for: shown, operation: .translate) != nil }
        translator.releaseStatuses()

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(coordinator.job(for: translated, operation: .translate) === job, "The person's stays")
        XCTAssertEqual(coordinator.job(for: shown, operation: .translate)?.priority, .user)
        XCTAssertNil(translator.request(2), "Nothing starts in the background in their place")
    }

    func testNothingIsTranslatedInTheBackgroundOnceTheLibraryCloses() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        translator.holdStatuses()
        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")
        await waitUntil("it is checked") { translator.waitingForStatus == 1 }

        await coordinator.stopAndDrain()
        translator.releaseStatuses()

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(0))
    }

    func testNothingIsTranslatedInTheBackgroundByAnEngineThatIsntThisMacs() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator(tier: .cloud)
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })

        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(0), "Copied text never leaves this Mac to be translated")
    }

    func testABackgroundTranslationIsMadeInTheFirstLanguageThePersonPrefersWithoutAChoice() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "ja-JP", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french }, preferredLanguages: { ["ja-JP", "en-US"] })

        coordinator.translateAutomatically(new, fixed: nil, lastUsed: nil)

        _ = try await startedTranslation(translator, 0)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "ja-JP"))
    }

    func testABackgroundTranslationOfUpTo5000CharactersThatFindsNothingSaysNothing() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let longest = String(String(repeating: "Le rapport trimestriel est attendu vendredi. ", count: 120).prefix(5_000))
        XCTAssertEqual(longest.count, 5_000)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in longest })

        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")

        // 5,000 characters are translated; a translation that comes to nothing is said to nobody.
        try await startedTranslation(translator, 0).send(.started(info), .finished(.completed))
        await waitUntil("the job ends") { coordinator.job(for: new, operation: .translate) == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(coordinator.outcome(for: new, operation: .translate))
    }

    func testAskingForATranslationTheBackgroundIsMakingMakesItThePersons() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans")
        _ = try await startedTranslation(translator, 0)

        coordinator.translateUnlessMade(new, to: Locale.Language(identifier: "zh-Hans-CN"))

        await waitUntil("it is the person's") { coordinator.job(for: new, operation: .translate)?.priority == .user }
        _ = try await startedTranslation(translator, 1)
    }

    func testATranslationMadeForACardBeingViewedStopsWithoutAWordOnceTheCardIsLeft() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let copied = try await insertClip("Copied", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        coordinator.translateAutomatically(copied, fixed: nil, lastUsed: "zh-Hans")
        _ = try await startedTranslation(translator, 0)
        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)
        _ = try await startedTranslation(translator, 1)

        coordinator.stopTranslationWhileViewed(viewed)

        await waitUntil("it stops") { coordinator.job(for: viewed, operation: .translate) == nil }
        XCTAssertNil(coordinator.outcome(for: viewed, operation: .translate))
        // The one made for a copy, which gave way to it, is made again and goes on: only what was made for the card
        // being viewed stops.
        let copiedJob = try await startedTranslation(translator, 2)
        coordinator.stopTranslationWhileViewed(copied)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(copiedJob.wasCancelled)
        XCTAssertNotNil(coordinator.job(for: copied, operation: .translate))
        // One asked for while it is checked, and left before it starts, never starts.
        translator.holdStatuses()
        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)
        await waitUntil("it is checked") { translator.waitingForStatus == 1 }
        coordinator.stopTranslationWhileViewed(viewed)
        translator.releaseStatuses()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(coordinator.job(for: viewed, operation: .translate))
    }

    func testATranslationForACardThatGaveWayIsntAskedForAgainOnceTheCardIsLeft() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)
        _ = try await startedTranslation(translator, 0)

        // It gives way to the person's, and its card is left before it is asked for again.
        coordinator.translate(asked, to: Locale.Language(identifier: "zh-Hans-CN"))
        coordinator.stopTranslationWhileViewed(viewed)

        try await startedTranslation(translator, 1).send(.started(info), .delta("报告"), .finished(.completed))
        await waitUntil("the person's is saved") { hasSettled(coordinator, asked, .translate) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(translator.request(2))
        XCTAssertNil(coordinator.job(for: viewed, operation: .translate))
    }

    func testAnItemIsCheckedForTranslatingAutomaticallyOnceAtATime() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        translator.holdStatuses()

        // Asked again while it is checked, as a card read again for each keystroke of a search is, it is checked once.
        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)
        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)

        await waitUntil("it is checked") { translator.waitingForStatus >= 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(translator.waitingForStatus, 1)
        translator.releaseStatuses()
        _ = try await startedTranslation(translator, 0)
    }

    // MARK: Engines a person chooses

    func testWhatAPersonAsksForGoesToTheEngineTheyChoseInTheCloudLane() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Poster", into: controller)
        let clip = try await insertClip("Quarterly plan", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)

        let recognition = try XCTUnwrap(coordinator.extractText(from: image, keepingLineBreaks: true,
                                                                using: cloudRecognizer))
        let translation = try XCTUnwrap(coordinator.translate(clip, to: Locale.Language(identifier: "fr"),
                                                              using: cloudTranslator))

        XCTAssertEqual(recognition.lane, .cloud)
        XCTAssertEqual(recognition.priority, .user)
        XCTAssertEqual(translation.lane, .cloud)
        try await startedSource(cloudRecognizer, 0).send(.started(cloudInfo), .usage(cloudUsage), .delta("Open daily"),
                                                         .finished(.completed))
        try await startedTranslation(cloudTranslator, 0).send(.started(cloudInfo), .usage(cloudUsage),
                                                              .delta("Plan trimestriel"), .finished(.completed))
        await waitUntil("both are saved") {
            hasSettled(coordinator, image) && hasSettled(coordinator, clip, .translate)
        }
        // Each is kept with the model that made it and what it used.
        let recognized = try await store.result(for: image, operation: .extractText)
        XCTAssertEqual(recognized?.text, "Open daily")
        XCTAssertEqual(recognized?.engine, "Claude Haiku 5.5")
        XCTAssertEqual(recognized?.model, "claude-haiku-5-5")
        XCTAssertEqual(recognized?.usage, cloudUsage)
        let translated = try await store.result(for: clip, operation: .translate)
        XCTAssertEqual(translated?.text, "Plan trimestriel")
        XCTAssertEqual(translated?.engine, "Claude Haiku 5.5")
        XCTAssertNil(recognizer.source(0), "This Mac's engine was asked for nothing")
        XCTAssertNil(translator.request(0))
    }

    func testWhatIsAskedForUnlessMadeStartsWithTheEngineChosen() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Poster", into: controller)
        let clip = try await insertClip("Quarterly plan", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)

        coordinator.extractTextUnlessMade(from: image, keepingLineBreaks: false, using: cloudRecognizer)
        coordinator.translateUnlessMade(clip, to: Locale.Language(identifier: "fr"), using: cloudTranslator)

        _ = try await startedSource(cloudRecognizer, 0)
        _ = try await startedTranslation(cloudTranslator, 0)
        XCTAssertEqual(cloudRecognizer.layouts, [false])
        XCTAssertEqual(coordinator.job(for: image, operation: .extractText)?.lane, .cloud)
        XCTAssertEqual(coordinator.job(for: clip, operation: .translate)?.lane, .cloud)
        XCTAssertNil(recognizer.source(0))
        XCTAssertNil(translator.request(0))
    }

    func testAskedForAgainWhileTheStoreIsReadItStartsWithTheEngineAskedForLast() async throws {
        let (controller, store) = try await makeStore()
        let clip = try await insertClip("Quarterly plan", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)

        coordinator.translateUnlessMade(clip, to: Locale.Language(identifier: "fr"), using: cloudTranslator)
        coordinator.translateUnlessMade(clip, to: Locale.Language(identifier: "fr"))

        _ = try await startedTranslation(translator, 0)
        XCTAssertEqual(coordinator.job(for: clip, operation: .translate)?.lane, .onDevice)
        XCTAssertNil(cloudTranslator.request(0))
    }

    func testTheTextInAnImageIsRecognizedAndTranslatedWithTheEnginesChosen() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             recognizingWith: cloudRecognizer, translatingWith: cloudTranslator)

        let recognition = try await startedSource(cloudRecognizer, 0)
        XCTAssertEqual(coordinator.job(for: source, operation: .extractText)?.lane, .cloud)
        recognition.send(.started(cloudInfo), .delta("Open daily"), .finished(.completed))
        let translation = try await startedTranslation(cloudTranslator, 0)
        XCTAssertEqual(coordinator.job(for: source, operation: .translate)?.lane, .cloud)
        let text = try await XCTUnwrap(cloudTranslator.request(0)).text()
        XCTAssertEqual(text, "Open daily")
        translation.send(.started(cloudInfo), .delta("Ouvert tous les jours"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        XCTAssertNil(recognizer.source(0))
        XCTAssertNil(translator.request(0))
    }

    func testEachStepOfTranslatingTheTextInAnImageUsesItsOwnEngine() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)

        // The text is read on this Mac, and only the text goes to the cloud model to be translated.
        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                  translatingWith: cloudTranslator)

        try await startedSource(recognizer, 0).send(.started(info), .delta("Open daily"), .finished(.completed))
        _ = try await startedTranslation(cloudTranslator, 0)
        XCTAssertEqual(coordinator.job(for: source, operation: .translate)?.lane, .cloud)
        XCTAssertNil(translator.request(0))
    }

    func testTextKnownInAnImageIsTranslatedWithTheEngineChosenWithoutReadingItAgain() async throws {
        let (controller, store) = try await makeStore()
        let kept = try await insertClip("Kept", into: controller)
        let read = try await insertClip("Read", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                    texts: [.main: "Kept text"]),
                                 for: DerivedTextRequest(source: kept, operation: .extractText, keepsLineBreaks: true))
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: read, keepingLineBreaks: true)
        try await startedSource(recognizer, 0).send(.started(info), .delta("Read text"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, read) }
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)

        // Text kept from before, and text read in this session.
        coordinator.translateImageUnlessMade(kept, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             recognizingWith: cloudRecognizer, translatingWith: cloudTranslator)
        coordinator.translateText(inImage: read, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                  recognizingWith: cloudRecognizer, translatingWith: cloudTranslator)

        _ = try await startedTranslation(cloudTranslator, 0)
        _ = try await startedTranslation(cloudTranslator, 1)
        let first = try await XCTUnwrap(cloudTranslator.request(0)).text()
        let second = try await XCTUnwrap(cloudTranslator.request(1)).text()
        XCTAssertEqual(Set([first, second]), ["Kept text", "Read text"])
        XCTAssertNil(cloudRecognizer.source(0), "Nothing is read again")
    }

    func testATranslationWaitingForARecognitionUnderWayUsesTheEngineChosenForIt() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let recognition = try await startedSource(recognizer, 0)

        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                  translatingWith: cloudTranslator)
        recognition.send(.started(info), .delta("Open daily"), .finished(.completed))

        _ = try await startedTranslation(cloudTranslator, 0)
        let text = try await XCTUnwrap(cloudTranslator.request(0)).text()
        XCTAssertEqual(text, "Open daily")
        XCTAssertNil(translator.request(0))
    }

    func testTheTextInAnImageAskedForAgainWhileTheStoreIsReadUsesTheEnginesAskedForLast() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        let firstRecognizer = ScriptedRecognizer(tier: .cloud)
        let firstTranslator = ScriptedTranslator(tier: .cloud)
        let lastRecognizer = ScriptedRecognizer(tier: .cloud)
        let lastTranslator = ScriptedTranslator(tier: .cloud)

        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                  recognizingWith: firstRecognizer, translatingWith: firstTranslator)
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             recognizingWith: lastRecognizer, translatingWith: lastTranslator)

        try await startedSource(lastRecognizer, 0).send(.started(cloudInfo), .delta("Open daily"),
                                                        .finished(.completed))
        _ = try await startedTranslation(lastTranslator, 0)
        XCTAssertNil(firstRecognizer.source(0))
        XCTAssertNil(firstTranslator.request(0))
        XCTAssertNil(recognizer.source(0))
    }

    func testATranslationAskedForWhileTheTextInAnImageIsWaitedForUsesItsEngine() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let firstTranslator = ScriptedTranslator(tier: .cloud)
        let lastTranslator = ScriptedTranslator(tier: .cloud)

        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                  recognizingWith: cloudRecognizer, translatingWith: firstTranslator)
        coordinator.translateUnlessMade(source, to: Locale.Language(identifier: "de"), using: lastTranslator)

        // The image is read as it was asked to be, and its text translated as asked for last.
        try await startedSource(cloudRecognizer, 0).send(.started(cloudInfo), .delta("Open daily"),
                                                         .finished(.completed))
        _ = try await startedTranslation(lastTranslator, 0)
        XCTAssertEqual(lastTranslator.request(0)?.target, Locale.Language(identifier: "de"))
        XCTAssertNil(firstTranslator.request(0))
    }

    func testARecognitionAskedForWhileTheStoreIsReadIsWaitedForAndItsTextTranslatedWithTheEngineChosen() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)

        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                  translatingWith: cloudTranslator)
        coordinator.extractText(from: source, keepingLineBreaks: true)

        let recognition = try await startedSource(recognizer, 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(recognizer.source(1), "The recognition under way is waited for")
        recognition.send(.started(info), .delta("Open daily"), .finished(.completed))
        _ = try await startedTranslation(cloudTranslator, 0)
        XCTAssertNil(translator.request(0))
    }

    func testAPersonsRequestToACloudModelTakesOverWhatIsMadeInTheBackground() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let source = try await insertClip("Poster", into: controller)
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        coordinator.extractAutomatically(source, keepingLineBreaks: true)
        let background = try await startedSource(recognizer, 0)

        let job = try XCTUnwrap(coordinator.extractText(from: source, keepingLineBreaks: true, using: cloudRecognizer))

        XCTAssertEqual(job.lane, .cloud)
        XCTAssertEqual(job.priority, .user)
        await waitUntil("the background recognition stops") { background.wasCancelled }
        _ = try await startedSource(cloudRecognizer, 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(recognizer.source(1), "What gave way isn't asked for again")
    }

    func testWhatIsMadeOfCopiesStaysOnThisMacWhateverAPersonChose() async throws {
        let (controller, store) = try await makeStore()
        let asked = try await insertClip("Asked", into: controller)
        let copied = try await insertClip("Copied", into: controller)
        let image = try await insertClip("Poster", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator,
                                                    text: { _ in Self.french })
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let cloudTranslator = ScriptedTranslator(tier: .cloud)
        coordinator.translate(asked, to: Locale.Language(identifier: "zh-Hans-CN"), using: cloudTranslator)
        coordinator.extractText(from: asked, keepingLineBreaks: true, using: cloudRecognizer)

        coordinator.translateAutomatically(copied, fixed: nil, lastUsed: "zh-Hans")
        coordinator.extractAutomatically(image, keepingLineBreaks: true)

        await waitUntil("both wait in the background") {
            coordinator.job(for: copied, operation: .translate) != nil
                && coordinator.job(for: image, operation: .extractText) != nil
        }
        XCTAssertEqual(coordinator.job(for: copied, operation: .translate)?.lane, .onDevice)
        XCTAssertEqual(coordinator.job(for: image, operation: .extractText)?.lane, .onDevice)
        XCTAssertNotNil(translator.request(0))
        XCTAssertNotNil(recognizer.source(0))
        XCTAssertNil(cloudTranslator.request(1), "The cloud models are asked only for what the person asked for")
        XCTAssertNil(cloudRecognizer.source(1))
    }

    // MARK: Reading and translating the text in an image in one request

    /// A response that holds the text in an image and its translation, each in its tag.
    private func tagged(_ text: String, _ translation: String) -> String {
        "<\(PromptTask.imageTextTag)>\(text)</\(PromptTask.imageTextTag)>"
            + "<\(PromptTask.translationTag)>\(translation)</\(PromptTask.translationTag)>"
    }

    /// Asks for the text in `source` to be translated into French by cloud models, the translator `translator`.
    private func translateInOneRequest(_ coordinator: DerivedTextCoordinator, _ source: ContentRef,
                                       with translator: ScriptedImageTranslator, into target: String = "fr") {
        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: target), keepingLineBreaks: false,
                                             recognizingWith: ScriptedRecognizer(tier: .cloud),
                                             translatingWith: translator)
    }

    func testAnImageIsReadAndTranslatedInOneRequestWhenBothAreCloudModelsThatReadImages() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        func picture(width: Int) throws -> CGImage {
            try XCTUnwrap(CGContext(data: nil, width: width, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        }
        let fullImage = try picture(width: 8)
        let unreadable: @Sendable (ContentRef) async throws -> CGImage = { _ in
            throw PreviewLoadError.couldNotDecodeImage
        }
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator,
                                                    image: { _ in fullImage }, backgroundImage: unreadable)
        let source = try await insertClip("Poster", into: controller)
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let cloudTranslator = ScriptedImageTranslator()

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: false,
                                             recognizingWith: cloudRecognizer, translatingWith: cloudTranslator)

        let request = try await startedImageTranslation(cloudTranslator, 0)
        let asked = try XCTUnwrap(cloudTranslator.imageRequest(0))
        XCTAssertEqual(asked.target, Locale.Language(identifier: "fr"))
        XCTAssertFalse(asked.keepsLineBreaks)
        let read = try await asked.image()
        XCTAssertEqual(read.width, 8, "The image is read whole")
        // The request is the image's recognition, which the translation waits for.
        XCTAssertEqual(coordinator.job(for: source, operation: .extractText)?.lane, .cloud)
        XCTAssertEqual(coordinator.job(for: source, operation: .extractText)?.priority, .user)
        XCTAssertNil(coordinator.job(for: source, operation: .translate))
        XCTAssertEqual(coordinator.translationWaitingForText(source), Locale.Language(identifier: "fr"))
        request.send(.started(cloudInfo), .delta(tagged("Open daily", "Ouvert tous les jours")), .usage(cloudUsage),
                     .finished(.completed))
        await waitUntil("both are saved") {
            hasSettled(coordinator, source, .translate) && hasSettled(coordinator, source)
        }
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Ouvert tous les jours")
        XCTAssertEqual(translated?.targetLanguage, "fr")
        XCTAssertEqual(translated?.usage, cloudUsage, "What the request used is counted once, with the translation")
        let text = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(text?.text, "Open daily")
        XCTAssertEqual(text?.engine, "Claude Haiku 5.5")
        XCTAssertEqual(text?.keepsLineBreaks, false)
        XCTAssertNil(text?.usage)
        XCTAssertNil(coordinator.translationWaitingForText(source))
        XCTAssertNil(cloudRecognizer.source(0))
        XCTAssertNil(recognizer.source(0))
        XCTAssertNil(cloudTranslator.text.request(0))
    }

    func testAnImageIsReadFirstWhenItsTranslatorReadsNoImagesOrItIsReadOnThisMac() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let first = try await insertClip("Poster", into: controller)
        let second = try await insertClip("Sign", into: controller)
        let third = try await insertClip("Menu", into: controller)
        let cloudRecognizer = ScriptedRecognizer(tier: .cloud)
        let readsNone = ScriptedImageTranslator(readsImages: false)
        let readsImages = ScriptedImageTranslator()

        // A translator that reads no images is given the text a cloud model read.
        coordinator.translateImageUnlessMade(first, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             recognizingWith: cloudRecognizer, translatingWith: readsNone)
        try await startedSource(cloudRecognizer, 0).send(.started(cloudInfo), .delta("Open daily"),
                                                         .finished(.completed))
        _ = try await startedTranslation(readsNone.text, 0)
        XCTAssertNil(readsNone.imageRequest(0))
        // An image read on this Mac stays on it, whether its engine is chosen or not: only its text goes.
        let onThisMac = ScriptedRecognizer()
        coordinator.translateImageUnlessMade(second, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             recognizingWith: onThisMac, translatingWith: readsImages)
        try await startedSource(onThisMac, 0).send(.started(info), .delta("Closed"), .finished(.completed))
        _ = try await startedTranslation(readsImages.text, 0)
        coordinator.translateImageUnlessMade(third, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                             translatingWith: readsImages)
        try await startedSource(recognizer, 0).send(.started(info), .delta("Soup"), .finished(.completed))
        _ = try await startedTranslation(readsImages.text, 1)
        XCTAssertNil(readsImages.imageRequest(0))
    }

    func testAResponseWhosePartsCantBeToldApartIsKeptWholeAsTheTranslation() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        try await startedImageTranslation(cloudTranslator, 0).send(.started(cloudInfo), .delta("Ouvert tous les jours"),
                                                                   .finished(.completed))

        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Ouvert tous les jours")
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertNil(read, "Nothing is kept as the image's text")
        XCTAssertNil(coordinator.outcome(for: source, operation: .extractText))
        XCTAssertNil(coordinator.job(for: source, operation: .extractText))
    }

    func testATranslationWithoutTheTextReadKeepsNothingAsTheImagesText() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        try await startedImageTranslation(cloudTranslator, 0).send(.started(cloudInfo),
                                                                   .delta(tagged("", "Ouvert tous les jours")),
                                                                   .finished(.completed))

        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertNil(read, "The image isn't kept as having no text")
        XCTAssertNil(coordinator.outcome(for: source, operation: .extractText))
    }

    func testTextReadWithoutATranslationIsTranslatedAsText() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        try await startedImageTranslation(cloudTranslator, 0).send(.started(cloudInfo),
                                                                   .delta(tagged("Open daily", "")),
                                                                   .finished(.completed))

        _ = try await startedTranslation(cloudTranslator.text, 0)
        let text = try await XCTUnwrap(cloudTranslator.text.request(0)).text()
        XCTAssertEqual(text, "Open daily")
        await waitUntil("the text is saved") { hasSettled(coordinator, source) }
    }

    func testAnImageReadInOneRequestWithNoTextIsKeptAsHavingNone() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Blank", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        try await startedImageTranslation(cloudTranslator, 0).send(.started(cloudInfo), .delta(tagged("", "")),
                                                                   .finished(.completed))

        await waitUntil("both say there is no text") {
            coordinator.outcome(for: source, operation: .translate) == .noText
                && coordinator.outcome(for: source, operation: .extractText) == .noText
        }
        await coordinator.stopAndDrain()
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "", "That it has no text is kept")
    }

    func testTheTextReadIsWholeOnceItsTagClosesHoweverTheRequestEnds() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)

        request.send(.started(cloudInfo),
                     .delta("<\(PromptTask.imageTextTag)>Open daily</\(PromptTask.imageTextTag)>"
                                + "<\(PromptTask.translationTag)>Ouv"))
        request.end(throwing: GenerationError.interrupted)

        await waitUntil("the text is saved") { hasSettled(coordinator, source) }
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "Open daily")
        XCTAssertEqual(read?.status, .complete)
        // The translation that was cut off is made from the whole text, as after a recognition.
        _ = try await startedTranslation(cloudTranslator.text, 0)
        let text = try await XCTUnwrap(cloudTranslator.text.request(0)).text()
        XCTAssertEqual(text, "Open daily")
    }

    func testATranslationWhoseTagClosedIsWholeHoweverTheRequestEnds() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)

        request.send(.started(cloudInfo), .delta(tagged("Open daily", "Ouvert tous les jours")))
        request.end(throwing: GenerationError.interrupted)

        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Ouvert tous les jours")
        XCTAssertEqual(translated?.status, .complete)
        XCTAssertNil(cloudTranslator.text.request(0))
    }

    func testACutOffTranslationIsMadeFromTheWholeText() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        try await startedImageTranslation(cloudTranslator, 0).send(
            .started(cloudInfo), .delta("<\(PromptTask.imageTextTag)>Open daily</\(PromptTask.imageTextTag)>"
                                            + "<\(PromptTask.translationTag)>Ouv"), .finished(.truncated))

        _ = try await startedTranslation(cloudTranslator.text, 0)
        let text = try await XCTUnwrap(cloudTranslator.text.request(0)).text()
        XCTAssertEqual(text, "Open daily")
    }

    func testAFailureBeforeTheTextClosesShowsInBothColumns() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)

        request.send(.started(cloudInfo), .delta("<\(PromptTask.imageTextTag)>Open da"))
        request.end(throwing: GenerationError.interrupted)

        await waitUntil("both say why") {
            coordinator.outcome(for: source, operation: .extractText) == .failed(.interrupted)
                && coordinator.outcome(for: source, operation: .translate) == .failed(.interrupted)
        }
        XCTAssertNil(cloudTranslator.text.request(0))
    }

    func testTextOutsideTheTagsIsntTakenForATranslation() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        try await startedImageTranslation(cloudTranslator, 0).send(
            .started(cloudInfo), .delta("<\(PromptTask.imageTextTag)>Open daily</\(PromptTask.imageTextTag)>"
                                            + "\nLet me know if you need anything else."), .finished(.completed))

        _ = try await startedTranslation(cloudTranslator.text, 0)
        let text = try await XCTUnwrap(cloudTranslator.text.request(0)).text()
        XCTAssertEqual(text, "Open daily")
    }

    func testADeclinedTranslationIsntAskedForAgainFromTheText() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        try await startedImageTranslation(cloudTranslator, 0).send(
            .started(cloudInfo), .delta("<\(PromptTask.imageTextTag)>Open daily</\(PromptTask.imageTextTag)>"),
            .finished(.refused))

        await waitUntil("the text is saved") { hasSettled(coordinator, source) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloudTranslator.text.request(0))
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertNil(translated)
        // The translation says the model declined it.
        guard case .failed(let error)? = coordinator.outcome(for: source, operation: .translate) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: source, operation: .translate)))")
        }
        XCTAssertEqual(error, GenerationError(kind: .declined,
                                              message: "Claude Haiku 5.5 declined to translate this text."))
    }

    func testARequestAModelDeclinedSaysSoAndNamesTheModel() async throws {
        let (controller, store) = try await makeStore()
        let note = try await insertClip("Note", into: controller)
        let image = try await insertClip("Poster", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let cloud = ScriptedImageTranslator()
        let reader = ScriptedRecognizer(tier: .cloud)
        func failure(_ source: ContentRef, _ operation: DerivedTextOperation) -> GenerationError? {
            guard case .failed(let error)? = coordinator.outcome(for: source, operation: operation) else { return nil }
            return error
        }

        // A translation the model declined.
        coordinator.translate(note, to: Locale.Language(identifier: "fr"), using: cloud)
        try await startedTranslation(cloud.text, 0).send(.started(cloudInfo), .finished(.refused))
        await waitUntil("it says so") { failure(note, .translate) != nil }
        XCTAssertEqual(failure(note, .translate),
                       GenerationError(kind: .declined, message: "Claude Haiku 5.5 declined to translate this text."))
        // Declined before the model said its name, it is a cloud model's.
        let other = try await insertClip("Other note", into: controller)
        coordinator.translate(other, to: Locale.Language(identifier: "fr"), using: cloud)
        try await startedTranslation(cloud.text, 1).send(.finished(.refused))
        await waitUntil("it says so too") { failure(other, .translate) != nil }
        XCTAssertEqual(failure(other, .translate)?.message, "The cloud model declined to translate this text.")

        // The text in an image the model declined to read, and the translation that waited for it.
        coordinator.translateText(inImage: image, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true,
                                  recognizingWith: reader)
        try await started(reader, 0).send(.started(cloudInfo), .finished(.refused))
        await waitUntil("both say so") { failure(image, .extractText) != nil && failure(image, .translate) != nil }
        let declined = GenerationError(kind: .declined,
                                       message: "Claude Haiku 5.5 declined to read the text in this image.")
        XCTAssertEqual(failure(image, .extractText), declined)
        XCTAssertEqual(failure(image, .translate), declined)
        XCTAssertEqual(coordinator.engineName(for: image, operation: .translate), "Claude Haiku 5.5")
    }

    func testStoppingTheTextStopsItsTranslationToo() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)
        request.send(.started(cloudInfo),
                     .delta("<\(PromptTask.imageTextTag)>Open daily</\(PromptTask.imageTextTag)>"
                                + "<\(PromptTask.translationTag)>Ouv"))
        await waitUntil("the text has come") {
            coordinator.job(for: source, operation: .extractText)?.snapshot.text() == "Open daily"
        }

        coordinator.stop(source, operation: .extractText)

        await waitUntil("the text is saved") { hasSettled(coordinator, source) }
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.status, .complete, "Its tag had closed")
        XCTAssertNil(coordinator.translationWaitingForText(source))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloudTranslator.text.request(0))
        XCTAssertNil(coordinator.outcome(for: source, operation: .translate))
    }

    func testStoppingTheTextStopsATranslationAskedForMeanwhileToo() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)
        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "de"), keepingLineBreaks: false,
                                  recognizingWith: ScriptedRecognizer(tier: .cloud), translatingWith: cloudTranslator)
        request.send(.started(cloudInfo),
                     .delta("<\(PromptTask.imageTextTag)>Open daily</\(PromptTask.imageTextTag)>"))
        await waitUntil("the text has come") {
            coordinator.job(for: source, operation: .extractText)?.snapshot.text() == "Open daily"
        }

        coordinator.stop(source, operation: .extractText)

        await waitUntil("the text is saved") { hasSettled(coordinator, source) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloudTranslator.text.request(0), "Nothing waited for it goes on")
        XCTAssertNil(coordinator.translationWaitingForText(source))
    }

    func testTheRequestsOwnTranslationIsKeptWhenTheSameIsAskedForAsItEnds() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)
        // Asked for again unless made, and still reading what was kept as the request ends.
        let busy = try await occupyWriter(of: controller)
        translateInOneRequest(coordinator, source, with: cloudTranslator)

        request.send(.started(cloudInfo), .delta(tagged("Open daily", "Ouvert tous les jours")),
                     .finished(.completed))
        try await busy.value

        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Ouvert tous les jours")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloudTranslator.text.request(0), "Nothing is translated again")
    }

    func testAnotherLanguageAskedForMeanwhileTranslatesTheTextRead() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)

        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "de"), keepingLineBreaks: false,
                                  recognizingWith: ScriptedRecognizer(tier: .cloud), translatingWith: cloudTranslator)
        XCTAssertEqual(coordinator.translationWaitingForText(source), Locale.Language(identifier: "de"))
        request.send(.started(cloudInfo), .delta(tagged("Open daily", "Ouvert tous les jours")),
                     .finished(.completed))

        let translation = try await startedTranslation(cloudTranslator.text, 0)
        XCTAssertEqual(cloudTranslator.text.request(0)?.target, Locale.Language(identifier: "de"))
        let text = try await XCTUnwrap(cloudTranslator.text.request(0)).text()
        XCTAssertEqual(text, "Open daily")
        translation.send(.started(cloudInfo), .delta("Täglich geöffnet"), .finished(.completed))
        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Täglich geöffnet", "The language asked for last")
        XCTAssertNil(cloudTranslator.imageRequest(1), "The image isn't sent again")
    }

    func testAnotherLanguageAskedForMeanwhileSaysSoWhenNoTextWasRead() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)
        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "de"), keepingLineBreaks: false,
                                  recognizingWith: ScriptedRecognizer(tier: .cloud), translatingWith: cloudTranslator)

        request.send(.started(cloudInfo), .delta(tagged("", "Ouvert tous les jours")), .finished(.completed))

        let notToldApart = GenerationError(
            kind: .streamInterrupted, message: "The text in this image couldn't be told apart from its translation.")
        await waitUntil("the translation asked for says why it wasn't made") {
            coordinator.outcome(for: source, operation: .translate) == .failed(notToldApart)
        }
        XCTAssertNil(coordinator.translationWaitingForText(source))
        XCTAssertNil(cloudTranslator.text.request(0))
    }

    func testATranslationUnderWayMeanwhileIsntReplacedByTheRequests() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        let other = ScriptedTranslator(tier: .cloud)
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)
        coordinator.translate(source, to: Locale.Language(identifier: "de"), using: other)
        let translation = try await startedTranslation(other, 0)

        request.send(.started(cloudInfo), .delta(tagged("Open daily", "Ouvert tous les jours")),
                     .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, source) }
        translation.send(.started(cloudInfo), .delta("Täglich geöffnet"), .finished(.completed))

        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Täglich geöffnet")
    }

    func testTheSameLanguageAskedForMeanwhileIsTheRequestsOwn() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)

        translateInOneRequest(coordinator, source, with: cloudTranslator)
        try await Task.sleep(for: .milliseconds(100))
        request.send(.started(cloudInfo), .delta(tagged("Open daily", "Ouvert tous les jours")),
                     .finished(.completed))

        await waitUntil("the translation is saved") { hasSettled(coordinator, source, .translate) }
        let translated = try await store.result(for: source, operation: .translate)
        XCTAssertEqual(translated?.text, "Ouvert tous les jours")
        XCTAssertNil(cloudTranslator.text.request(0), "Nothing is translated again")
        XCTAssertNil(cloudTranslator.imageRequest(1))
    }

    func testNothingElseReadsTheImageWhileTheRequestDoes() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        // A recognition in the background gives way to it.
        coordinator.extractAutomatically(source, keepingLineBreaks: true)
        let background = try await startedSource(recognizer, 0)

        translateInOneRequest(coordinator, source, with: cloudTranslator)

        _ = try await startedImageTranslation(cloudTranslator, 0)
        await waitUntil("the background recognition stops") { background.wasCancelled }
        // Opening the text column, or what Extract text automatically asks for, reads it no more.
        coordinator.extractTextUnlessMade(from: source, keepingLineBreaks: true)
        coordinator.extractAutomatically(source, keepingLineBreaks: true, whileViewed: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(1))
        XCTAssertNil(cloudTranslator.imageRequest(1))
    }

    func testARecognitionAskedForMeanwhileTakesOverAndItsTextIsTranslated() async throws {
        let (controller, store) = try await makeStore()
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)

        coordinator.extractText(from: source, keepingLineBreaks: true)

        await waitUntil("the request stops") { request.wasCancelled }
        try await startedSource(recognizer, 0).send(.started(info), .delta("Read on this Mac"), .finished(.completed))
        await waitUntil("the recognition is saved") { hasSettled(coordinator, source) }
        let read = try await store.result(for: source, operation: .extractText)
        XCTAssertEqual(read?.text, "Read on this Mac")
        // The translation asked for waits for the text that took over, and translates it.
        _ = try await startedTranslation(cloudTranslator.text, 0)
        let text = try await XCTUnwrap(cloudTranslator.text.request(0)).text()
        XCTAssertEqual(text, "Read on this Mac")
    }

    func testStoppingTheTranslationStopsTheRequest() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()
        translateInOneRequest(coordinator, source, with: cloudTranslator)
        let request = try await startedImageTranslation(cloudTranslator, 0)

        coordinator.stop(source, operation: .translate)

        await waitUntil("the request stops") { request.wasCancelled }
        XCTAssertNil(coordinator.translationWaitingForText(source))
        await waitUntil("it has ended") { coordinator.job(for: source, operation: .extractText) == nil }
        XCTAssertNil(coordinator.outcome(for: source, operation: .translate))
    }

    func testClosingTheLibraryWhileWhatWasKeptIsReadSendsNothing() async throws {
        let (controller, store) = try await makeStore()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let source = try await insertClip("Poster", into: controller)
        let cloudTranslator = ScriptedImageTranslator()

        // The store is read for the image's text first; the library closes meanwhile.
        coordinator.translateText(inImage: source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: false,
                                  recognizingWith: ScriptedRecognizer(tier: .cloud), translatingWith: cloudTranslator)
        await coordinator.stopAndDrain()

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(cloudTranslator.imageRequest(0))
    }

    // MARK: What the result columns show

    func testWhatTheTextColumnShowsIsWorkedOutFromTheJobsAndWhatWasKept() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Screenshot", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        func shown(read: Bool = true, kept: DerivedText? = nil) -> TextColumn {
            ResultColumnContents.text(for: source, in: coordinator,
                                      kept: read ? KeptResult(source: source, result: kept) : nil).column
        }

        // Until the store has said what it kept, the column waits; with nothing kept, it offers to extract the text.
        XCTAssertEqual(shown(read: false), .loading)
        XCTAssertEqual(shown(), .notStarted)
        // Text kept from before shows as it was made.
        let kept = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                           texts: [.main: "Kept plan"]),
                                        for: DerivedTextRequest(source: source, operation: .extractText,
                                                                keepsLineBreaks: false))
        XCTAssertEqual(shown(kept: kept), .text("Kept plan", keepsLineBreaks: false, status: .complete))
        // Under way, then made, and what was made is the result behind it.
        coordinator.extractText(from: source, keepingLineBreaks: true)
        let engine = try await started(recognizer, 0)
        guard case .recognizing = shown(kept: kept) else { return XCTFail("\(shown(kept: kept))") }
        engine.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the result is saved") { hasSettled(coordinator, source) }
        XCTAssertEqual(shown(kept: kept), .text("Quarterly plan", keepsLineBreaks: true, status: .complete))
        XCTAssertEqual(ResultColumnContents.text(for: source, in: coordinator,
                                                 kept: KeptResult(source: source, result: kept)).result?.text,
                       "Quarterly plan")
        // Tried again and failed, it says so beside what was made.
        coordinator.extractText(from: source, keepingLineBreaks: true)
        try await started(recognizer, 1).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                       message: "Synthetic failure."))
        await waitUntil("it failed") { coordinator.failure(for: source, operation: .extractText) != nil }
        guard case .failedAgain(.text("Quarterly plan", _, _), _) = shown(kept: kept) else {
            return XCTFail("\(shown(kept: kept))")
        }

        // A first recognition of another image that fails: it says why once the store has said it kept nothing, and
        // beside what it kept from before.
        let diagram = try await insertClip("Diagram", into: controller)
        func shownForDiagram(read: Bool = true, kept: DerivedText? = nil) -> TextColumn {
            ResultColumnContents.text(for: diagram, in: coordinator,
                                      kept: read ? KeptResult(source: diagram, result: kept) : nil).column
        }
        coordinator.extractText(from: diagram, keepingLineBreaks: true)
        try await started(recognizer, 2).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                       message: "Synthetic failure."))
        // A first failure leaves nothing made before: it is the recognition's ending, not a failure beside a result.
        await waitUntil("it failed") {
            if case .failed? = coordinator.outcome(for: diagram, operation: .extractText) { return true }
            return false
        }
        XCTAssertEqual(shownForDiagram(read: false), .loading)
        guard case .failed = shownForDiagram() else { return XCTFail("\(shownForDiagram())") }
        let keptDiagram = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                                  texts: [.main: "Kept diagram"]),
                                               for: DerivedTextRequest(source: diagram, operation: .extractText,
                                                                       keepsLineBreaks: false))
        guard case .failedAgain(.text("Kept diagram", _, _), _) = shownForDiagram(kept: keptDiagram) else {
            return XCTFail("\(shownForDiagram(kept: keptDiagram))")
        }
        // What the store said of other content isn't this image's: the column still reads.
        XCTAssertEqual(ResultColumnContents.text(for: diagram, in: coordinator,
                                                 kept: KeptResult(source: source, result: nil)).column, .loading)
        XCTAssertEqual(ResultColumnContents.text(for: diagram, in: coordinator,
                                                 kept: KeptResult(source: diagram, result: kept)).column, .loading)
    }

    func testARequestThatCantGoEndsAtOnceWithoutWaitingForAPlaceAmongCloudRequests() async throws {
        let (controller, store) = try await makeStore()
        var notes: [ContentRef] = []
        for index in 0..<4 { notes.append(try await insertClip("Note \(index)", into: controller)) }
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let french = Locale.Language(identifier: "fr")
        // Three requests to a cloud model take every place there is.
        let cloud = ScriptedImageTranslator()
        for note in notes.prefix(3) { coordinator.translate(note, to: french, using: cloud) }
        for index in 0..<3 { _ = try await startedTranslation(cloud.text, index) }
        let earlier = try XCTUnwrap(coordinator.translate(notes[3], to: french, using: cloud), "Waiting its turn")
        let noKey = ProviderConnections.noKey(for: .anthropic)

        coordinator.translate(notes[3], to: french, using: RefusedEngine(reason: noKey))

        // It says why at once, a cloud model's, and stops the request it replaces; nothing waits or says it is sent.
        guard case .failed(let error)? = coordinator.outcome(for: notes[3], operation: .translate) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: notes[3], operation: .translate)))")
        }
        XCTAssertEqual(error, noKey)
        XCTAssertNil(coordinator.job(for: notes[3], operation: .translate))
        XCTAssertEqual(coordinator.engineName(for: notes[3], operation: .translate), GenerationInfo.cloudModel)
        await waitUntil("the request it replaces stops") { earlier.snapshot.phase == .stopped(.superseded) }
        XCTAssertEqual(cloud.text.request(3)?.generation.startCount, 0, "The one it replaces never went")

        // One under way is replaced alike: it stops, and its item shows why at once.
        coordinator.translate(notes[0], to: french, using: RefusedEngine(reason: noKey))

        XCTAssertNil(coordinator.job(for: notes[0], operation: .translate))
        guard case .failed? = coordinator.outcome(for: notes[0], operation: .translate) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: notes[0], operation: .translate)))")
        }
        await waitUntil("the request under way stops") { cloud.text.request(0)?.generation.wasCancelled == true }
    }

    func testAColumnShowingWhatTheStoreKeptSaysWhatMadeIt() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Diagram", into: controller)
        let note = try await insertClip("Note", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        let claude = GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5")
        let keptText = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: claude,
                                                               texts: [.main: "Kept diagram"]),
                                            for: DerivedTextRequest(source: image, operation: .extractText,
                                                                    keepsLineBreaks: false))
        let keptTranslation = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: claude,
                                                                      texts: [.main: "Note gardée"]),
                                                   for: DerivedTextRequest(source: note, operation: .translate,
                                                                           targetLanguage: "fr"))
        func text() -> ResultColumnContents.Contents<TextColumn> {
            ResultColumnContents.text(for: image, in: coordinator, kept: KeptResult(source: image, result: keptText))
        }
        func translation() -> ResultColumnContents.Contents<TranslationColumn> {
            ResultColumnContents.translation(for: note, isImage: false, in: coordinator,
                                             kept: KeptResult(source: note, result: keptTranslation))
        }

        // Shown as it was kept, each is said to be what made it.
        XCTAssertEqual(text().keptBy, "Claude Haiku 5.5")
        XCTAssertEqual(translation().keptBy, "Claude Haiku 5.5")

        // Tried again on this Mac, each fails: what was kept still shows, still said to be Claude's, beside a failure
        // that is this Mac's.
        coordinator.extractText(from: image, keepingLineBreaks: true)
        try await started(recognizer, 0).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                       message: "Synthetic failure."))
        coordinator.translate(note, to: Locale.Language(identifier: "ja"))
        try await startedTranslation(translator, 0).end(throwing: GenerationError(kind: .engineUnavailable,
                                                                                  message: "Synthetic failure."))
        await waitUntil("both failed") {
            guard case .failedAgain = text().column, case .failedAgain = translation().column else { return false }
            return true
        }
        XCTAssertEqual(text().keptBy, "Claude Haiku 5.5")
        XCTAssertEqual(translation().keptBy, "Claude Haiku 5.5")
        XCTAssertEqual(coordinator.engineName(for: image, operation: .extractText), GenerationInfo.onThisMac)
        XCTAssertEqual(coordinator.engineName(for: note, operation: .translate), GenerationInfo.onThisMac)

        // Made in this session, the text is said to be nothing kept: the library knows what made it.
        coordinator.extractText(from: image, keepingLineBreaks: true)
        try await started(recognizer, 1).send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the result is saved") {
            if case .saved? = coordinator.outcome(for: image, operation: .extractText) { return true }
            return false
        }
        XCTAssertEqual(text().column, .text("Quarterly plan", keepsLineBreaks: true, status: .complete))
        XCTAssertNil(text().keptBy)
        XCTAssertEqual(coordinator.engineName(for: image, operation: .extractText), "On this Mac")
    }

    func testWhatTheTranslationColumnShowsIsWorkedOutFromTheJobsAndWhatWasKept() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Note", into: controller)
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator)
        func shown(read: Bool = true, kept: DerivedText? = nil, isImage: Bool = false) -> TranslationColumn {
            ResultColumnContents.translation(for: source, isImage: isImage, in: coordinator,
                                             kept: read ? KeptResult(source: source, result: kept) : nil).column
        }

        XCTAssertEqual(shown(read: false), .loading)
        XCTAssertEqual(shown(), .notStarted)
        // A translation kept from before shows as it is, in whatever language it is in.
        let kept = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                           texts: [.main: "Note gardée"]),
                                        for: DerivedTextRequest(source: source, operation: .translate,
                                                                targetLanguage: "fr"))
        XCTAssertEqual(shown(kept: kept), .translation("Note gardée", into: "fr", status: .complete))
        XCTAssertEqual(ResultColumnContents.translation(for: source, isImage: false, in: coordinator,
                                                        kept: KeptResult(source: source, result: kept)).result?.text,
                       "Note gardée")
        // Under way, into the language asked for.
        coordinator.translate(source, to: Locale.Language(identifier: "zh-Hans"))
        let engine = try await startedTranslation(translator, 0)
        guard case .translating(_, let into) = shown() else { return XCTFail("\(shown())") }
        XCTAssertEqual(into, "zh-Hans")
        // Nothing in it to translate, said for a text and for an image's text.
        engine.send(.started(info), .finished(.completed))
        await waitUntil("it has ended") { hasSettled(coordinator, source, .translate) }
        XCTAssertEqual(shown(), .nothingToTranslate(into: "zh-Hans"))
        XCTAssertEqual(shown(isImage: true), .noTextInImage(into: "zh-Hans"))
    }

    // MARK: Helpers

    // MARK: Extract text automatically

    func testANewImageIsRecognizedInTheBackgroundBehindWhatThePersonAskedFor() async throws {
        let (controller, store) = try await makeStore()
        let asked = try await insertClip("Asked", into: controller)
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: asked, keepingLineBreaks: true)
        let first = try await started(recognizer, 0)

        coordinator.extractAutomatically(new, keepingLineBreaks: false)

        await waitUntil("the background recognition waits") { coordinator.job(for: new, operation: .extractText) != nil }
        XCTAssertEqual(coordinator.job(for: new, operation: .extractText)?.priority, .automatic)
        XCTAssertEqual(coordinator.job(for: new, operation: .extractText)?.hasStarted, false, "Behind the person's")
        XCTAssertNil(coordinator.outcome(for: new, operation: .extractText))
        first.send(.started(info), .delta("Asked text"), .finished(.completed))
        let second = try await started(recognizer, 1)
        XCTAssertEqual(recognizer.layouts, [true, false], "In the layout asked for")
        second.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, new) }
        let saved = try await store.result(for: new, operation: .extractText)
        XCTAssertEqual(saved?.text, "Quarterly plan", "Kept as any recognized text is")
    }

    func testABackgroundRecognitionThatFailsSaysNothingAndKeepsNothing() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        try await started(recognizer, 0).end(throwing: GenerationError(
            kind: .engineUnavailable, message: "Text couldn't be recognized in this image."))

        await waitUntil("the job ends") { coordinator.job(for: new, operation: .extractText) == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(coordinator.outcome(for: new, operation: .extractText), "Nobody asked, so nothing is said")
        XCTAssertNil(coordinator.failure(for: new, operation: .extractText))
        let saved = try await store.result(for: new, operation: .extractText)
        XCTAssertNil(saved)
    }

    func testBackgroundRecognitionNeverReplacesWhatThePersonAskedForOrWhatWasMadeOrKept() async throws {
        let (controller, store) = try await makeStore()
        let asked = try await insertClip("Asked", into: controller)
        let kept = try await insertClip("Kept", into: controller)
        try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info, texts: [.main: "Kept text"]),
                             for: DerivedTextRequest(source: kept, operation: .extractText))
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: asked, keepingLineBreaks: true)
        let personal = try await started(recognizer, 0)

        coordinator.extractAutomatically(asked, keepingLineBreaks: false)
        XCTAssertEqual(coordinator.job(for: asked, operation: .extractText)?.priority, .user, "While it runs")
        personal.send(.started(info), .delta("Asked text"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, asked) }
        coordinator.extractAutomatically(asked, keepingLineBreaks: false)
        coordinator.extractAutomatically(kept, keepingLineBreaks: false)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(1), "Made, or kept from before")
        XCTAssertNil(coordinator.job(for: kept, operation: .extractText))
    }

    func testABackgroundRecognitionGivesWayToWhatThePersonAsksForAndIsAskedAgainAfter() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        let background = try await started(recognizer, 0)

        coordinator.extractText(from: asked, keepingLineBreaks: true)

        let personal = try await started(recognizer, 1)
        XCTAssertTrue(background.wasCancelled, "It doesn't make the person wait")
        await waitUntil("it waits again") {
            coordinator.job(for: new, operation: .extractText)?.priority == .automatic
        }
        XCTAssertNil(coordinator.outcome(for: new, operation: .extractText), "Nothing is said of it meanwhile")
        personal.send(.started(info), .delta("Asked text"), .finished(.completed))
        let again = try await started(recognizer, 2)
        again.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, new) }
        let saved = try await store.result(for: new, operation: .extractText)
        XCTAssertEqual(saved?.text, "Quarterly plan")
    }

    func testTheSameRecognitionAskedForByThePersonTakesOverTheOneInTheBackground() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        _ = try await started(recognizer, 0)

        coordinator.extractTextUnlessMade(from: new, keepingLineBreaks: true)

        await waitUntil("it is the person's") { coordinator.job(for: new, operation: .extractText)?.priority == .user }
    }

    func testWhatThePersonAsksForWhileABackgroundRecognitionIsCheckedComesFirst() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        // The store is still read for the one in the background when the person asks for the same.
        coordinator.extractAutomatically(new, keepingLineBreaks: false)
        coordinator.extractText(from: new, keepingLineBreaks: true)

        let personal = try await started(recognizer, 0)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(personal.wasCancelled)
        XCTAssertEqual(coordinator.job(for: new, operation: .extractText)?.priority, .user)
        XCTAssertEqual(recognizer.layouts, [true], "Nothing is started in the background in its place")
    }

    func testTranslatingTheTextInAnImageTakesOverItsBackgroundRecognition() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)
        coordinator.extractAutomatically(image, keepingLineBreaks: true)
        _ = try await started(recognizer, 0)

        coordinator.translateText(inImage: image, to: Locale.Language(identifier: "zh-Hans-CN"), keepingLineBreaks: true)

        // The translation waits for a recognition the person asked for, which a failure would tell them of.
        await waitUntil("the recognition is the person's") {
            coordinator.job(for: image, operation: .extractText)?.priority == .user
        }
        let personal = try await started(recognizer, 1)
        personal.send(.started(info), .delta(Self.french), .finished(.completed))
        _ = try await startedTranslation(translator, 0)
        let text = try await translator.request(0)?.text()
        XCTAssertEqual(text, Self.french)
    }

    func testTurningBackgroundRecognitionOffStopsWhatWaitsAndRunsButNotWhatThePersonAskedFor() async throws {
        let (controller, store) = try await makeStore()
        let running = try await insertClip("Running", into: controller)
        let waiting = try await insertClip("Waiting", into: controller)
        let checked = try await insertClip("Checked", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(running, keepingLineBreaks: true)
        let background = try await started(recognizer, 0)
        coordinator.extractAutomatically(waiting, keepingLineBreaks: true)
        await waitUntil("one waits behind it") { coordinator.job(for: waiting, operation: .extractText) != nil }
        coordinator.extractAutomatically(checked, keepingLineBreaks: true)
        // The one running gives way to the person's, and its end comes after Extract text automatically is turned off.
        coordinator.extractText(from: asked, keepingLineBreaks: true)

        coordinator.stopAutomaticExtraction()

        XCTAssertTrue(background.wasCancelled)
        await waitUntil("they are gone") {
            [running, waiting, checked].allSatisfy { coordinator.job(for: $0, operation: .extractText) == nil }
        }
        let personal = try await started(recognizer, 2)
        XCTAssertEqual(coordinator.job(for: asked, operation: .extractText)?.priority, .user)
        personal.send(.started(info), .delta("Asked text"), .finished(.completed))
        await waitUntil("the person's is saved") { hasSettled(coordinator, asked) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(3), "Nothing more is recognized in the background")
        XCTAssertNil(coordinator.job(for: running, operation: .extractText), "Nor asked for again")
    }

    func testABackgroundRecognitionShowsNoMarkUntilItIsMade() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        let background = try await started(recognizer, 0)

        XCTAssertNil(ResultMarks.text(for: new, kind: .image, in: coordinator, kept: [:], answered: []),
                     "Nothing is said of it while it runs")

        background.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, new) }
        XCTAssertEqual(ResultMarks.text(for: new, kind: .image, in: coordinator, kept: [:], answered: []), .hasText)
    }

    func testABackgroundRecognitionReadsTheImageScaledDownAndThePersonsReadsItWhole() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let recognizer = ScriptedRecognizer()
        func picture(width: Int) throws -> CGImage {
            try XCTUnwrap(CGContext(data: nil, width: width, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        }
        let (whole, scaled) = (try picture(width: 8), try picture(width: 4))
        let coordinator = try await makeCoordinator(controller, store, recognizer, image: { _ in whole },
                                                    backgroundImage: { _ in scaled })

        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        _ = try await started(recognizer, 0)
        coordinator.extractText(from: asked, keepingLineBreaks: true)

        let background = try await recognizer.image(0)()
        XCTAssertEqual(background.width, 4, "Scaled down first in the background")
        let personal = try await recognizer.image(1)()
        XCTAssertEqual(personal.width, 8, "Read whole for the person")
    }

    func testOnlyATallImageIsntScaledDownInTheBackground() {
        XCTAssertEqual(DerivedTextCoordinator.backgroundPixelLimit(for: CGSize(width: 8_064, height: 6_048)),
                       16_000_000, "A photo")
        XCTAssertEqual(DerivedTextCoordinator.backgroundPixelLimit(for: CGSize(width: 9_000, height: 2_000)),
                       16_000_000, "A wide image")
        XCTAssertNil(DerivedTextCoordinator.backgroundPixelLimit(for: CGSize(width: 3_024, height: 15_000)),
                     "A long screenshot is read in strips at its own size, so that its small text is found")
        XCTAssertNil(DerivedTextCoordinator.backgroundPixelLimit(for: CGSize(width: 2_000, height: 4_001)))
        XCTAssertEqual(DerivedTextCoordinator.backgroundPixelLimit(for: CGSize(width: 2_000, height: 4_000)), 16_000_000,
                       "Twice as tall as wide is not yet tall")
    }

    func testATranslationMadeForTheViewedCardThatTheStoreDoesntTakeSaysWhy() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        // Read in another store generation: the store takes nothing made from it.
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    identity: StoreIdentity(storeID: UUID(), generation: UUID()),
                                                    text: { _ in Self.french })
        coordinator.translateAutomatically(new, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)

        try await startedTranslation(translator, 0).send(.started(info), .delta("季度报告将于周五提交。"), .finished(.completed))

        // The person watched it being made.
        await waitUntil("the store's answer shows") {
            if case .failed? = coordinator.outcome(for: new, operation: .translate) { return true }
            return false
        }
    }

    func testABackgroundRecognitionTheStoreDoesntTakeLeavesThePersonsFailureTheLatestEnding() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    identity: StoreIdentity(storeID: UUID(), generation: UUID()))
        coordinator.extractText(from: new, keepingLineBreaks: true)
        try await started(recognizer, 0).end(throwing: GenerationError(
            kind: .engineUnavailable, message: "Text couldn't be recognized in this image."))
        await waitUntil("the failure shows") { coordinator.showsLatestEnding(for: new, operation: .extractText) }

        // Copied again, it is read in the background, and the store doesn't take what it makes.
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        try await started(recognizer, 1).send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the job ends") { coordinator.job(for: new, operation: .extractText) == nil }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(coordinator.showsLatestEnding(for: new, operation: .extractText), "The person's failure, as before")
    }

    func testTheTextColumnShowsNothingOfABackgroundRecognitionUntilItsTextIsMade() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        let background = try await started(recognizer, 0)
        let none = KeptResult(source: new, result: nil)

        XCTAssertEqual(ResultColumnContents.text(for: new, in: coordinator, kept: none).column, .notStarted,
                       "It offers to extract the text, which takes the recognition over")

        background.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, new) }
        guard case .text(let text, _, _) = ResultColumnContents.text(for: new, in: coordinator, kept: none).column else {
            return XCTFail("Once made, the text shows")
        }
        XCTAssertEqual(text, "Quarterly plan")
    }

    func testABackgroundRecognitionTheStoreDoesntTakeSaysNothing() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        // Read in another store generation: the store takes nothing made from it.
        let coordinator = try await makeCoordinator(controller, store, recognizer,
                                                    identity: StoreIdentity(storeID: UUID(), generation: UUID()))
        coordinator.extractAutomatically(new, keepingLineBreaks: true)

        try await started(recognizer, 0).send(.started(info), .delta("Quarterly plan"), .finished(.completed))

        await waitUntil("the job ends") { coordinator.job(for: new, operation: .extractText) == nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(coordinator.outcome(for: new, operation: .extractText), "Nobody asked, so nothing is said")
        XCTAssertNil(coordinator.failure(for: new, operation: .extractText))
    }

    func testAnImageABackgroundRecognitionFoundNoTextInIsntReadAgainInTheBackground() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)

        try await started(recognizer, 0).send(.started(info), .finished(.completed))

        await waitUntil("the job ends") { coordinator.job(for: new, operation: .extractText) == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(coordinator.latestEnding(for: new, operation: .extractText), "Nothing found, said to nobody")
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(1), "Copied again, it isn't read again")
        coordinator.extractText(from: new, keepingLineBreaks: true)
        _ = try await started(recognizer, 1)
    }

    func testTheViewedCardIsRecognizedAheadOfCopiesAndShownInTheColumnButNotOnTheCard() async throws {
        let (controller, store) = try await makeStore()
        let copied = try await insertClip("Copied", into: controller)
        let viewed = try await insertClip("Viewed", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(copied, keepingLineBreaks: true)
        let fromCopy = try await started(recognizer, 0)

        coordinator.extractAutomatically(viewed, keepingLineBreaks: false, whileViewed: true)

        let forViewed = try await started(recognizer, 1)
        XCTAssertTrue(fromCopy.wasCancelled, "What was copied gives way to the card shown")
        XCTAssertEqual(coordinator.job(for: viewed, operation: .extractText)?.priority, .viewed)
        guard case .recognizing = ResultColumnContents.text(
            for: viewed, in: coordinator, kept: KeptResult(source: viewed, result: nil)
        ).column else { return XCTFail("The column shows it") }
        XCTAssertNil(ResultMarks.text(for: viewed, kind: .image, in: coordinator, kept: [:], answered: []),
                     "No mark on its card")
        forViewed.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the text is saved") { hasSettled(coordinator, viewed) }
        _ = try await started(recognizer, 2)
        XCTAssertEqual(coordinator.job(for: copied, operation: .extractText)?.priority, .automatic,
                       "The copied one is asked for again behind it")
    }

    func testLeavingTheViewedCardStopsItsRecognitionKeepingNothing() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(viewed, keepingLineBreaks: true, whileViewed: true)
        let source = try await started(recognizer, 0)

        coordinator.stopExtractionWhileViewed(viewed)

        XCTAssertTrue(source.wasCancelled)
        await waitUntil("the job ends") { coordinator.job(for: viewed, operation: .extractText) == nil }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(coordinator.outcome(for: viewed, operation: .extractText))
        XCTAssertNil(recognizer.source(1), "Nor asked for again")
        let saved = try await store.result(for: viewed, operation: .extractText)
        XCTAssertNil(saved)
    }

    func testAViewedCardWhoseRecognitionThePersonSawFailKeepsSayingWhy() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: viewed, keepingLineBreaks: true)
        try await started(recognizer, 0).end(throwing: GenerationError(
            kind: .engineUnavailable, message: "Text couldn't be recognized in this image."))
        await waitUntil("the failure shows") { coordinator.job(for: viewed, operation: .extractText) == nil }

        coordinator.extractAutomatically(viewed, keepingLineBreaks: true, whileViewed: true)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(1))
    }

    func testAViewedCardTheBackgroundFoundNoTextInIsntReadAgain() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        try await started(recognizer, 0).send(.started(info), .finished(.completed))
        await waitUntil("the job ends") { coordinator.job(for: new, operation: .extractText) == nil }

        // Shown in the text column, it isn't read again: that it has no text is kept, and the person may try again.
        coordinator.extractAutomatically(new, keepingLineBreaks: true, whileViewed: true)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(1))
    }

    func testAViewedCardIsReadWholeAndSaysWhenItHasNoText() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        func picture(width: Int) throws -> CGImage {
            try XCTUnwrap(CGContext(data: nil, width: width, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        }
        let (whole, scaled) = (try picture(width: 8), try picture(width: 4))
        let coordinator = try await makeCoordinator(controller, store, recognizer, image: { _ in whole },
                                                    backgroundImage: { _ in scaled })

        coordinator.extractAutomatically(new, keepingLineBreaks: true, whileViewed: true)

        try await started(recognizer, 0).send(.started(info), .finished(.completed))
        let read = try await recognizer.image(0)()
        XCTAssertEqual(read.width, 8, "Read whole")
        await waitUntil("it says so") { coordinator.outcome(for: new, operation: .extractText) == .noText }
        XCTAssertEqual(ResultColumnContents.text(for: new, in: coordinator,
                                                 kept: KeptResult(source: new, result: nil)).column, .noText)
    }

    func testAViewedRecognitionThatGaveWayIsAskedForAgainOnlyWhileItsCardShows() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(viewed, keepingLineBreaks: true, whileViewed: true)
        _ = try await started(recognizer, 0)

        // It gives way to what the person asks for, and is asked for again behind it while its card shows.
        coordinator.extractText(from: asked, keepingLineBreaks: true)
        try await started(recognizer, 1).send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        _ = try await started(recognizer, 2)
        XCTAssertEqual(coordinator.job(for: viewed, operation: .extractText)?.priority, .viewed)
        // Once its card is left, it isn't.
        coordinator.extractText(from: asked, keepingLineBreaks: false)
        coordinator.stopExtractionWhileViewed(viewed)
        _ = try await started(recognizer, 3)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(4))
        XCTAssertNil(coordinator.job(for: viewed, operation: .extractText))
    }

    func testAViewedRecognitionThatFailsSaysNothing() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(viewed, keepingLineBreaks: true, whileViewed: true)

        try await started(recognizer, 0).end(throwing: GenerationError(
            kind: .engineUnavailable, message: "Text couldn't be recognized in this image."))

        await waitUntil("the job ends") { coordinator.job(for: viewed, operation: .extractText) == nil }
        XCTAssertNil(coordinator.outcome(for: viewed, operation: .extractText))
        XCTAssertEqual(ResultColumnContents.text(for: viewed, in: coordinator,
                                                 kept: KeptResult(source: viewed, result: nil)).column, .notStarted,
                       "The column offers to extract the text, as before")
    }

    func testARecognitionThePersonAsksForOnTheViewedCardGoesOnWhenItIsLeft() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(viewed, keepingLineBreaks: true, whileViewed: true)
        let background = try await started(recognizer, 0)

        // ⇧⌘T on the card makes it the person's: it goes on once the card is left.
        coordinator.extractTextUnlessMade(from: viewed, keepingLineBreaks: true)
        let asked = try await started(recognizer, 1)
        XCTAssertTrue(background.wasCancelled)
        coordinator.stopExtractionWhileViewed(viewed)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(asked.wasCancelled)
        XCTAssertEqual(coordinator.job(for: viewed, operation: .extractText)?.priority, .user)
    }

    func testAViewedTranslationThatFindsNothingToTranslateSaysSo() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)

        try await startedTranslation(translator, 0).send(.started(info), .finished(.completed))

        // The person watched it being made: the column says there was nothing in it to translate.
        await waitUntil("it says so") { coordinator.outcome(for: viewed, operation: .translate) == .noText }
    }

    func testLeavingACardDoesntStopWhatIsCheckedForItsCopy() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        // Made for the card being viewed, its translation fails, which says nothing.
        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)
        try await startedTranslation(translator, 0).end(throwing: GenerationError(
            kind: .engineUnavailable, message: "Translation isn't available on this Mac."))
        await waitUntil("it ends") { coordinator.job(for: viewed, operation: .translate) == nil }
        // Copied again meanwhile, the clip is checked for translating automatically.
        translator.holdStatuses()
        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans")
        await waitUntil("it is checked") { translator.waitingForStatus == 1 }

        // The card is left: what the copy asked for goes on.
        coordinator.stopTranslationWhileViewed(viewed)
        translator.releaseStatuses()

        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(coordinator.job(for: viewed, operation: .translate)?.priority, .automatic)
    }

    func testTurningBackgroundRecognitionOffStopsTheViewedCardsToo() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(viewed, keepingLineBreaks: true, whileViewed: true)
        let source = try await started(recognizer, 0)

        coordinator.stopAutomaticExtraction()

        XCTAssertTrue(source.wasCancelled)
    }

    func testATranslationForTheViewedCardThatGaveWayIsAskedForAgainWhileItShows() async throws {
        let (controller, store) = try await makeStore()
        let viewed = try await insertClip("Viewed", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer(), translator: translator,
                                                    text: { _ in Self.french })
        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)
        _ = try await startedTranslation(translator, 0)

        coordinator.translate(asked, to: Locale.Language(identifier: "zh-Hans-CN"))

        try await startedTranslation(translator, 1).send(.started(info), .delta("报告"), .finished(.completed))
        _ = try await startedTranslation(translator, 2)
        XCTAssertEqual(coordinator.job(for: viewed, operation: .translate)?.priority, .viewed)
    }

    func testATranslationForTheViewedCardGoesAheadOfRecognitionsFromCopies() async throws {
        let (controller, store) = try await makeStore()
        let copied = try await insertClip("Copied", into: controller)
        let viewed = try await insertClip("Viewed", into: controller)
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "fr-FR", "zh-Hans-CN"])
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator,
                                                    text: { _ in Self.french })
        coordinator.extractAutomatically(copied, keepingLineBreaks: true)
        let fromCopy = try await started(recognizer, 0)

        coordinator.translateAutomatically(viewed, fixed: nil, lastUsed: "zh-Hans", whileViewed: true)

        _ = try await startedTranslation(translator, 0)
        XCTAssertTrue(fromCopy.wasCancelled, "It doesn't wait behind what was copied")
        XCTAssertEqual(coordinator.job(for: viewed, operation: .translate)?.priority, .viewed)
    }

    func testAnImageABackgroundRecognitionFoundNoTextInIsKeptAsSoForLaterSessions() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)

        try await started(recognizer, 0).send(.started(info), .finished(.completed))

        // Nobody is told, and that the image has no text is kept.
        await waitUntil("the job ends") { coordinator.job(for: new, operation: .extractText) == nil }
        XCTAssertNil(coordinator.latestEnding(for: new, operation: .extractText), "Nothing found, said to nobody")
        await coordinator.stopAndDrain()
        let kept = try await store.result(for: new, operation: .extractText)
        XCTAssertEqual(kept?.text, "")
        // In a later session, copied again, it isn't read again.
        let later = ScriptedRecognizer()
        let next = try await makeCoordinator(controller, store, later)
        next.extractAutomatically(new, keepingLineBreaks: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(later.source(0))
    }

    func testTranslatingAnImageKeptAsHavingNoTextSaysSoWithoutRecognizingItAgain() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Blank", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info, texts: [.main: ""]),
                                 for: DerivedTextRequest(source: source, operation: .extractText))
        let recognizer = ScriptedRecognizer()
        let translator = ScriptedTranslator()
        let coordinator = try await makeCoordinator(controller, store, recognizer, translator: translator)

        coordinator.translateImageUnlessMade(source, to: Locale.Language(identifier: "fr"), keepingLineBreaks: true)

        await waitUntil("it says there is nothing to translate") {
            coordinator.outcome(for: source, operation: .translate) == .noText
        }
        XCTAssertNil(recognizer.source(0), "Not recognized again")
        XCTAssertNil(translator.request(0))
    }

    func testAnImageKeptAsHavingNoTextSaysSoWithNothingToTakeOrMark() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Blank", into: controller)
        let coordinator = try await makeCoordinator(controller, store, ScriptedRecognizer())
        let saved = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                            texts: [.main: ""]),
                                         for: DerivedTextRequest(source: source, operation: .extractText))
        let noText = try XCTUnwrap(saved)

        let shown = ResultColumnContents.text(for: source, in: coordinator,
                                              kept: KeptResult(source: source, result: noText))

        XCTAssertEqual(shown.column, .noText)
        XCTAssertNil(shown.result, "Nothing to paste, copy or save")
        XCTAssertTrue(shown.column.offersTryAgain)
        let summaries = try await store.summaries(of: [source], operation: .extractText)
        XCTAssertNil(ResultMarks.text(for: source, kind: .image, in: coordinator, kept: summaries,
                                      answered: [source]), "No mark on its card")
    }

    func testTheTextAPersonAsksForIsntHiddenByABackgroundFindingSavedAfterIt() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractAutomatically(new, keepingLineBreaks: true)
        let background = try await started(recognizer, 0)
        // The store is busy as the background finds no text, and the person asks for the text meanwhile.
        let busy = try await occupyWriter(of: controller)
        background.send(.started(info), .finished(.completed))
        await waitUntil("the background job ends") { coordinator.job(for: new, operation: .extractText) == nil }
        coordinator.extractText(from: new, keepingLineBreaks: true)

        try await started(recognizer, 1).send(.started(info), .delta("Quarterly plan"), .finished(.completed))

        try await busy.value
        await coordinator.stopAndDrain()
        guard case .saved(let result)? = coordinator.outcome(for: new, operation: .extractText) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: new, operation: .extractText)))")
        }
        XCTAssertEqual(result.text, "Quarterly plan")
    }

    func testARecognitionThatFailsOnAnImageKeptAsHavingNoTextLeavesThatAndMarksNothing() async throws {
        let (controller, store) = try await makeStore()
        let source = try await insertClip("Blank", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let saved = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info,
                                                            texts: [.main: ""]),
                                         for: DerivedTextRequest(source: source, operation: .extractText))
        let noText = try XCTUnwrap(saved)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        coordinator.extractText(from: source, keepingLineBreaks: true)

        try await started(recognizer, 0).end(throwing: failure)

        await waitUntil("it failed") { hasSettled(coordinator, source) }
        let shown = ResultColumnContents.text(for: source, in: coordinator,
                                              kept: KeptResult(source: source, result: noText))
        XCTAssertEqual(shown.column, .failedAgain(.noText, failure))
        let summaries = try await store.summaries(of: [source], operation: .extractText)
        XCTAssertNil(ResultMarks.text(for: source, kind: .image, in: coordinator, kept: summaries, answered: [source]),
                     "What was found stays, as when it is found in this session")
    }

    // MARK: Recognize Existing Images…

    func testAnExistingImageIsKeptWithoutBeingShownAndIsDoneOnceKept() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let unchanged = expectation(description: "nothing a surface watches changes")
        unchanged.isInverted = true
        withObservationTracking {
            _ = coordinator.outcome(for: image, operation: .extractText)
        } onChange: {
            unchanged.fulfill()
        }

        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: false) }
        try await started(recognizer, 0).send(.started(info), .delta("Quarterly plan"), .finished(.completed))

        let ended = await reading.value
        XCTAssertEqual(ended, .done)
        let kept = try await store.result(for: image, operation: .extractText)
        XCTAssertEqual(kept?.text, "Quarterly plan")
        XCTAssertEqual(kept?.keepsLineBreaks, false)
        // Nobody asked for it or watches it: a library's worth of text isn't held here, nor shown, nor said.
        XCTAssertNil(coordinator.outcome(for: image, operation: .extractText))
        XCTAssertNil(coordinator.latestEnding(for: image, operation: .extractText))
        await fulfillment(of: [unchanged], timeout: 0.2)
    }

    func testAnExistingImageWithNoTextIsKeptAsSoWithoutBeingShown() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        try await started(recognizer, 0).send(.started(info), .finished(.completed))

        let ended = await reading.value
        XCTAssertEqual(ended, .done)
        let kept = try await store.result(for: image, operation: .extractText)
        XCTAssertEqual(kept?.text, "", "That it has no text is kept")
        XCTAssertNil(coordinator.outcome(for: image, operation: .extractText))
        XCTAssertEqual(recognizer.layouts, [true])
    }

    func testAnExistingImageWhoseTextTheStoreDoesntTakeIsLeftToBeReadAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let current = try await controller.identity()
        let recognizer = ScriptedRecognizer()
        // As when the library has since become another, nothing it makes is kept.
        let another = StoreIdentity(storeID: current.storeID, generation: UUID())
        let coordinator = try await makeCoordinator(controller, store, recognizer, identity: another)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        try await started(recognizer, 0).send(.started(info), .delta("Quarterly plan"), .finished(.completed))

        let ended = await reading.value

        XCTAssertEqual(ended, .failed, "Not done: another run reads it")
        XCTAssertNil(coordinator.outcome(for: image, operation: .extractText), "Nor is anything said")
        let kept = try await store.result(for: image, operation: .extractText)
        XCTAssertNil(kept)
    }

    func testAskingForTheTextOfImagesReadForExistingImagesShowsWhatWasKept() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let blank = try await insertClip("Blank", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        try await started(recognizer, 0).send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        _ = await reading.value
        let blankReading = Task { await coordinator.readExistingImage(blank, keepingLineBreaks: true) }
        try await started(recognizer, 1).send(.started(info), .finished(.completed))
        _ = await blankReading.value

        // A column that read the store before they were kept offers to extract their text, which shows what was kept.
        coordinator.extractTextUnlessMade(from: image, keepingLineBreaks: true)
        coordinator.extractTextUnlessMade(from: blank, keepingLineBreaks: true)

        await waitUntil("what was kept shows") {
            coordinator.outcome(for: image, operation: .extractText) != nil
                && coordinator.outcome(for: blank, operation: .extractText) != nil
        }
        let readBefore = KeptResult(source: image, result: nil)
        XCTAssertEqual(ResultColumnContents.text(for: image, in: coordinator, kept: readBefore).column,
                       .text("Quarterly plan", keepsLineBreaks: true, status: .complete))
        XCTAssertEqual(coordinator.outcome(for: blank, operation: .extractText), .noText)
        XCTAssertNil(coordinator.latestEnding(for: image, operation: .extractText), "No ending is said")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(recognizer.source(2), "Nothing is read again")
    }

    func testTheViewedCardTakesOverTheExistingImageBeingReadForIt() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        let existing = try await started(recognizer, 0)

        // Meanwhile the image's card shows in the text column.
        coordinator.extractAutomatically(image, keepingLineBreaks: true, whileViewed: true)

        let viewed = try await started(recognizer, 1)
        XCTAssertTrue(existing.wasCancelled)
        let ended = await reading.value
        XCTAssertEqual(ended, .stopped, "To be read again")
        let again = await coordinator.readExistingImage(image, keepingLineBreaks: true)
        XCTAssertEqual(again, .done, "Left to the card's")
        XCTAssertEqual(coordinator.job(for: image, operation: .extractText)?.priority, .viewed)
        viewed.send(.started(info), .delta("Quarterly plan"), .finished(.completed))
        await waitUntil("the column shows it") { coordinator.outcome(for: image, operation: .extractText) != nil }
        XCTAssertNil(recognizer.source(2))
    }

    func testTheViewedCardShowsTextKeptForItSinceItsColumnReadTheStore() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let copy = try await insertClip("Copy", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        // Read for existing images after the column read the store, their text is kept but not shown.
        for (index, source) in [image, copy].enumerated() {
            let reading = Task { await coordinator.readExistingImage(source, keepingLineBreaks: true) }
            try await started(recognizer, index).send(.started(info), .delta("Quarterly plan"), .finished(.completed))
            _ = await reading.value
        }

        coordinator.extractAutomatically(image, keepingLineBreaks: true, whileViewed: true)
        coordinator.extractAutomatically(copy, keepingLineBreaks: true)

        await waitUntil("the column shows it") { coordinator.outcome(for: image, operation: .extractText) != nil }
        guard case .saved(let shown)? = coordinator.outcome(for: image, operation: .extractText) else {
            return XCTFail("\(String(describing: coordinator.outcome(for: image, operation: .extractText)))")
        }
        XCTAssertEqual(shown.text, "Quarterly plan")
        XCTAssertNil(coordinator.latestEnding(for: image, operation: .extractText), "No ending is said")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(coordinator.outcome(for: copy, operation: .extractText), "Nobody watches a copy's")
        XCTAssertNil(recognizer.source(2), "Neither is read again")
    }

    func testStoppingWhatIsReadBeforeItsJobStartsStartsNone() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        // The store is busy, so the reading waits on it before it starts.
        let busy = try await occupyWriter(of: controller)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        try await Task.sleep(for: .milliseconds(50))

        coordinator.stopReadingExistingImages()

        let ended = await reading.value
        XCTAssertEqual(ended, .stopped)
        XCTAssertNil(recognizer.source(0))
        try await busy.value
    }

    func testTheViewedCardsCheckThatStartsWhileAnExistingImageIsReadGoesAhead() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let busy = try await occupyWriter(of: controller)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        try await Task.sleep(for: .milliseconds(50))

        // Meanwhile the image's card shows in the text column.
        coordinator.extractAutomatically(image, keepingLineBreaks: true, whileViewed: true)

        let ended = await reading.value
        XCTAssertEqual(ended, .done, "Left to the card's")
        _ = try await started(recognizer, 0)
        XCTAssertEqual(coordinator.job(for: image, operation: .extractText)?.priority, .viewed)
        try await busy.value
    }

    func testAnExistingImageTheStoreCantBeAskedAboutEndsTheRun() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        try await controller.close()

        let ended = await coordinator.readExistingImage(image, keepingLineBreaks: true)

        XCTAssertEqual(ended, .unavailable)
        XCTAssertNil(recognizer.source(0))
    }

    func testAPersonsRequestForTheImageBeingReadTakesItOver() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        let existing = try await started(recognizer, 0)

        coordinator.extractText(from: image, keepingLineBreaks: true)

        let ended = await reading.value
        XCTAssertEqual(ended, .stopped, "To be read again")
        XCTAssertTrue(existing.wasCancelled)
        // Read again, it is the person's now.
        let again = await coordinator.readExistingImage(image, keepingLineBreaks: true)
        XCTAssertEqual(again, .done)
        XCTAssertEqual(coordinator.job(for: image, operation: .extractText)?.priority, .user)
    }

    func testAnExistingImageWithTextKeptOrUnderWayIsDoneWithoutReadingIt() async throws {
        let (controller, store) = try await makeStore()
        let kept = try await insertClip("Kept", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: info, texts: [.main: "Plan"]),
                                 for: DerivedTextRequest(source: kept, operation: .extractText))
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        coordinator.extractText(from: asked, keepingLineBreaks: true)
        let personal = try await started(recognizer, 0)

        let keptReading = await coordinator.readExistingImage(kept, keepingLineBreaks: true)
        let askedReading = await coordinator.readExistingImage(asked, keepingLineBreaks: true)

        XCTAssertEqual(keptReading, .done)
        XCTAssertEqual(askedReading, .done, "The person's goes on")
        XCTAssertFalse(personal.wasCancelled)
        XCTAssertNil(recognizer.source(1))
    }

    func testAnExistingImageGivesWayToThePersonsAndIsLeftToBeReadAgain() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let asked = try await insertClip("Asked", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        let existing = try await started(recognizer, 0)

        coordinator.extractText(from: asked, keepingLineBreaks: true)

        let ended = await reading.value
        XCTAssertEqual(ended, .gaveWay)
        XCTAssertTrue(existing.wasCancelled)
        try await started(recognizer, 1).send(.started(info), .delta("Asked"), .finished(.completed))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(2), "Not asked for again here: Recognize Existing Images… reads it again")
    }

    func testTurningExtractTextAutomaticallyOffLeavesExistingImagesBeingRead() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        let existing = try await started(recognizer, 0)

        coordinator.stopAutomaticExtraction()

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(existing.wasCancelled)
        // What is read for existing images stops as that is stopped.
        coordinator.stopReadingExistingImages()
        let ended = await reading.value
        XCTAssertEqual(ended, .stopped)
        XCTAssertTrue(existing.wasCancelled)
    }

    func testAnExistingImageThatCantBeReadSaysSo() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }

        try await started(recognizer, 0).end(throwing: GenerationError(
            kind: .engineUnavailable, message: "Text couldn't be recognized in this image."))

        let ended = await reading.value
        XCTAssertEqual(ended, .failed)
        let kept = try await store.result(for: image, operation: .extractText)
        XCTAssertNil(kept)
    }

    func testAnExistingImageIsReadScaledDownAsANewCopyIs() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let recognizer = ScriptedRecognizer()
        func picture(width: Int) throws -> CGImage {
            try XCTUnwrap(CGContext(data: nil, width: width, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        }
        let (whole, scaled) = (try picture(width: 8), try picture(width: 4))
        let coordinator = try await makeCoordinator(controller, store, recognizer, image: { _ in whole },
                                                    backgroundImage: { _ in scaled })
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        _ = try await started(recognizer, 0)

        let read = try await recognizer.image(0)()

        XCTAssertEqual(read.width, 4)
        coordinator.stopReadingExistingImages()
        _ = await reading.value
    }

    func testNoExistingImageIsReadByAnEngineThatIsntThisMacsOrOnceTheLibraryCloses() async throws {
        let (controller, store) = try await makeStore()
        let image = try await insertClip("Image", into: controller)
        let other = try await insertClip("Other", into: controller)
        let cloud = try await makeCoordinator(controller, store, ScriptedRecognizer(tier: .cloud))
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        let reading = Task { await coordinator.readExistingImage(image, keepingLineBreaks: true) }
        _ = try await started(recognizer, 0)

        let viaCloud = await cloud.readExistingImage(other, keepingLineBreaks: true)
        await coordinator.stopAndDrain()
        let closing = await reading.value
        let afterClose = await coordinator.readExistingImage(other, keepingLineBreaks: true)

        XCTAssertEqual(viaCloud, .unavailable)
        XCTAssertEqual(closing, .unavailable)
        XCTAssertEqual(afterClose, .unavailable)
    }

    func testNothingIsRecognizedInTheBackgroundByAnEngineThatIsntThisMacs() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer(tier: .cloud)
        let coordinator = try await makeCoordinator(controller, store, recognizer)

        coordinator.extractAutomatically(new, keepingLineBreaks: true)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(0), "An image copied never leaves this Mac to be read")
        XCTAssertNil(coordinator.job(for: new, operation: .extractText))
    }

    func testNothingIsRecognizedInTheBackgroundOnceTheLibraryCloses() async throws {
        let (controller, store) = try await makeStore()
        let new = try await insertClip("New", into: controller)
        let recognizer = ScriptedRecognizer()
        let coordinator = try await makeCoordinator(controller, store, recognizer)
        await coordinator.stopAndDrain()

        coordinator.extractAutomatically(new, keepingLineBreaks: true)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(0))
    }

    private func makeStore() async throws -> (PersistenceController, DerivedTextStore) {
        let directory = SearchTestSupport.directory()
        let controller = try PersistenceController(directory: directory)
        addTeardownBlock {
            try? await controller.close()
            try? FileManager.default.removeItem(at: directory)
        }
        return (controller, DerivedTextStore(controller: controller))
    }

    /// A coordinator whose requests to Anthropic's and OpenAI's synthetic models go without asking, as a person agreed
    /// for images and for text, with `now` as its clock.
    private func makeCloudCoordinator(_ controller: PersistenceController, _ store: DerivedTextStore,
                                      _ recognizer: ScriptedRecognizer,
                                      translator: ScriptedTranslator = ScriptedTranslator(),
                                      now: @escaping () -> Date = { Date() }) async throws -> DerivedTextCoordinator {
        let suiteName = "DerivedTextCoordinatorTests.cloud.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        preferences.remember(.image, to: .anthropic)
        preferences.remember(.text, to: .anthropic)
        preferences.remember(.image, to: .openAI)
        preferences.remember(.text, to: .openAI)
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                              list: ProvidersStandIn().list)
        _ = try await connections.keep(ProviderListing(key: APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd"),
                                                       provider: .anthropic, models: [], listed: Date()))
        _ = try await connections.keep(ProviderListing(key: APIKey("sk-proj-synthetic-key-for-tests-only-0123-WxYz"),
                                                       provider: .openAI, models: [], listed: Date()))
        let coordinator = DerivedTextCoordinator(
            store: store, identity: try await controller.identity(), recognizer: recognizer, translator: translator,
            preferredLanguages: { ["zh-Hans-CN", "en-US"] },
            image: { _ in throw PreviewLoadError.couldNotDecodeImage }, text: { _ in "Synthetic text" },
            consent: SendConsent(preferences: preferences, connections: connections), now: now)
        addTeardownBlock { await coordinator.stopAndDrain() }
        return coordinator
    }

    /// Anthropic's answer to too many requests, asking to wait `seconds`.
    private func tooManyRequests(waiting seconds: Int64) -> GenerationError {
        ProviderStream.rateLimited(retryAfter: .seconds(seconds), by: .anthropic)
    }

    private func makeCoordinator(
        _ controller: PersistenceController, _ store: DerivedTextStore, _ recognizer: ScriptedRecognizer,
        translator: any TranslationEngine = ScriptedTranslator(),
        identity: StoreIdentity? = nil,
        image: @escaping @Sendable (ContentRef) async throws -> CGImage = { _ in
            throw PreviewLoadError.couldNotDecodeImage
        },
        backgroundImage: (@Sendable (ContentRef) async throws -> CGImage)? = nil,
        text: @escaping @Sendable (ContentRef) async throws -> String = { _ in "Synthetic text" },
        preferredLanguages: @escaping @Sendable () -> [String] = { ["zh-Hans-CN", "en-US"] },
        now: @escaping () -> Date = { Date() }
    ) async throws -> DerivedTextCoordinator {
        let current = try await controller.identity()
        let coordinator = DerivedTextCoordinator(store: store, identity: identity ?? current, recognizer: recognizer,
                                                 translator: translator, preferredLanguages: preferredLanguages,
                                                 image: image, backgroundImage: backgroundImage, text: text, now: now)
        addTeardownBlock { await coordinator.stopAndDrain() }
        return coordinator
    }

    /// A synthetic text clip copied a moment ago. The store keeps results for any current item, so a text clip stands
    /// in for an image here.
    private func insertClip(_ text: String, into controller: PersistenceController) async throws -> ContentRef {
        let capture = try ContentStoreFixtures.capture([[("public.utf8-plain-text", Data(text.utf8))]])
        let item = ItemValue(title: text, captureID: capture.id, historyEligible: true, lastCopiedAt: Date(),
                             copyCount: 1)
        try await ContentStoreFixtures.insert(item, capture, into: controller)
        return ContentStoreFixtures.ref(item, capture)
    }

    /// Whether the latest job for `source` has ended and its result, if any, has been saved. Finding no text shows at
    /// once, before it is saved.
    private func hasSettled(_ coordinator: DerivedTextCoordinator, _ source: ContentRef,
                            _ operation: DerivedTextOperation = .extractText) -> Bool {
        switch coordinator.outcome(for: source, operation: operation) {
        case nil, .saving?: false
        default: true
        }
    }

    /// Holds the main thread, so that what the main actor would do meanwhile waits behind it.
    private func holdMainThread(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    /// Keeps the store's one writer busy for `seconds`, half a second unless said, so that a save made meanwhile
    /// waits. Returns once the work holds the writer.
    private func occupyWriter(of controller: PersistenceController,
                              for seconds: TimeInterval = 0.5) async throws -> Task<Void, any Error> {
        let holding = expectation(description: "the writer is busy")
        let busy = Task.detached {
            try await controller.perform { _ in
                holding.fulfill()
                Thread.sleep(forTimeInterval: seconds)
            }
        }
        await fulfillment(of: [holding], timeout: 5)
        return busy
    }

    /// Fails if a result for `source` is saved within the next 300 milliseconds.
    private func assertNoResultAppears(for source: ContentRef, in store: DerivedTextStore,
                                       file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<15 {
            if let saved = try await store.result(for: source, operation: .extractText) {
                return XCTFail("\(saved.text) was saved", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The recognizer's `index`th source, once its job has started reading it.
    private func started(_ recognizer: ScriptedRecognizer, _ index: Int) async throws -> ControlledSource {
        await waitUntil("source \(index) is read") { (recognizer.source(index)?.startCount ?? 0) > 0 }
        return try XCTUnwrap(recognizer.source(index))
    }
}

private final class ReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var read: [ContentRef] = []

    var refs: [ContentRef] { lock.withLock { read } }

    func record(_ ref: ContentRef) {
        lock.withLock { read.append(ref) }
    }
}
