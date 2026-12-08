import XCTest
@testable import Keeptide

/// Recognize Existing Images…: the library's images without text, counted, read one at a time, paused by the person,
/// a low battery or Low Power Mode, and stopped.
@MainActor
final class ExistingImageRecognitionTests: XCTestCase {
    func testItReadsEachImageWithoutTextOneAtATimeAndCountsWhatIsLeft() async throws {
        let library = Library(3)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        await recognition.refreshCount()
        XCTAssertEqual(recognition.remaining, 3)

        recognition.start()

        await waitUntil("the first is read") { library.reads.count == 1 }
        XCTAssertEqual(recognition.phase, .running)
        XCTAssertEqual(recognition.total, 3)
        XCTAssertEqual(library.layouts, [true], "In the layout Settings gives")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(library.reads.count, 1, "One at a time")
        library.end(.done)
        await waitUntil("the second is read") { library.reads.count == 2 }
        XCTAssertEqual(recognition.done, 1)
        library.end(.failed)
        await waitUntil("the third is read") { library.reads.count == 3 }
        library.end(.done)
        await waitUntil("the run ends") { recognition.phase == .idle }
        XCTAssertEqual(recognition.done, 3)
        await waitUntil("what is left is counted") { recognition.remaining == 1 }
        XCTAssertEqual(Set(library.reads).count, 3, "Each once")
        XCTAssertFalse(recognition.stoppedEarly)
    }

    func testPausingStopsTheImageBeingReadAndResumingReadsItFirst() async throws {
        let library = Library(2)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("the first is read") { library.reads.count == 1 }

        recognition.pause()

        XCTAssertEqual(recognition.phase, .paused(.person))
        XCTAssertEqual(library.stops, 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(library.reads.count, 1, "Nothing more is read while it is paused")
        recognition.resume()
        await waitUntil("the first is read again") { library.reads.count == 2 }
        XCTAssertEqual(library.reads.last, library.reads.first)
        XCTAssertEqual(recognition.phase, .running)
    }

    func testStoppingEndsTheRunAndCountsAgain() async throws {
        let library = Library(3)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("the first is read") { library.reads.count == 1 }
        library.end(.done)
        await waitUntil("the second is read") { library.reads.count == 2 }

        recognition.stop()

        XCTAssertEqual(library.stops, 1)
        await waitUntil("it ends") { recognition.phase == .idle }
        await waitUntil("what is left is counted") { recognition.remaining == 2 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(library.reads.count, 2)
        XCTAssertFalse(recognition.stoppedEarly, "The person stopped it")
    }

    func testAnImageThatGaveWayIsReadAgainBeforeTheNext() async throws {
        let library = Library(2)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("the first is read") { library.reads.count == 1 }

        library.end(.gaveWay)

        await waitUntil("it is read again") { library.reads.count == 2 }
        XCTAssertEqual(library.reads.last, library.reads.first)
        XCTAssertEqual(recognition.done, 0)
        library.end(.done)
        await waitUntil("the next is read") { library.reads.count == 3 }
        XCTAssertNotEqual(library.reads.last, library.reads.first)
        XCTAssertEqual(recognition.done, 1)
    }

    func testItWaitsWhileTheBatteryIsLowAndGoesOnOnceItIsnt() async throws {
        let library = Library(1)
        library.powerHold = .lowBattery
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))

        recognition.start()

        await waitUntil("it waits") { recognition.phase == .paused(.lowBattery) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(library.reads.isEmpty)
        library.powerHold = nil
        await waitUntil("it goes on") { library.reads.count == 1 }
        XCTAssertEqual(recognition.phase, .running)
    }

    func testItSaysWhetherALowBatteryOrLowPowerModeKeepsItWaiting() async throws {
        let library = Library(1)
        library.powerHold = .lowPowerMode
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))

        recognition.start()

        await waitUntil("it waits for Low Power Mode") { recognition.phase == .paused(.lowPowerMode) }
        library.powerHold = .lowBattery
        await waitUntil("it waits for the battery") { recognition.phase == .paused(.lowBattery) }
        // Resumed by the person, it still says why it waits.
        recognition.pause()
        library.powerHold = .lowPowerMode
        recognition.resume()
        XCTAssertEqual(recognition.phase, .paused(.lowPowerMode))
        library.powerHold = nil
        await waitUntil("it goes on") { library.reads.count == 1 }
        XCTAssertEqual(recognition.phase, .running)
    }

    func testThePersonsPauseOutlastsTheBatterysAndResumingWaitsForTheBattery() async throws {
        let library = Library(1)
        library.powerHold = .lowBattery
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("it waits") { recognition.phase == .paused(.lowBattery) }

        recognition.pause()

        XCTAssertEqual(recognition.phase, .paused(.person))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognition.phase, .paused(.person), "The person's, while the battery is still low")
        library.powerHold = nil
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognition.phase, .paused(.person))
        XCTAssertTrue(library.reads.isEmpty)
        // Resumed while the battery is low, it waits for the battery.
        library.powerHold = .lowBattery
        recognition.resume()
        await waitUntil("it waits for the battery") { recognition.phase == .paused(.lowBattery) }
        library.powerHold = nil
        await waitUntil("it goes on") { library.reads.count == 1 }
    }

    func testResumingWhileTheBatteryIsLowSaysItStillWaits() async throws {
        let library = Library(1)
        library.powerHold = .lowBattery
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .seconds(30))
        recognition.start()
        await waitUntil("it waits") { recognition.phase == .paused(.lowBattery) }
        recognition.pause()

        recognition.resume()

        XCTAssertEqual(recognition.phase, .paused(.lowBattery))
        recognition.stop()
        await waitUntil("it ends") { recognition.phase == .idle }
    }

    func testTheCountFollowsTheRun() async throws {
        let library = Library(3)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))

        recognition.start()

        await waitUntil("the first is read") { library.reads.count == 1 }
        XCTAssertEqual(recognition.remaining, 3, "Counted as the run lists them")
        library.end(.done)
        await waitUntil("the second is read") { library.reads.count == 2 }
        XCTAssertEqual(recognition.remaining, 2)
        library.end(.failed)
        await waitUntil("the third is read") { library.reads.count == 3 }
        XCTAssertEqual(recognition.remaining, 2, "One that failed is still without text")
        library.end(.done)
        await waitUntil("it ends") { recognition.phase == .idle }
        await waitUntil("counted again") { recognition.remaining == 1 }
    }

    func testTheRunEndsWhenNothingMoreCanBeReadAndSaysItStoppedEarly() async throws {
        let library = Library(2)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("the first is read") { library.reads.count == 1 }

        library.end(.unavailable)

        await waitUntil("it ends") { recognition.phase == .idle }
        XCTAssertTrue(recognition.stoppedEarly, "Settings says so")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(library.reads.count, 1)
        // A new run starts afresh.
        recognition.start()
        XCTAssertFalse(recognition.stoppedEarly)
        await waitUntil("it reads") { library.reads.count == 2 }
        recognition.stop()
        await waitUntil("it ends again") { recognition.phase == .idle }
    }

    func testARunStoppedAsItListsTheImagesDidntStopEarly() async throws {
        let library = Library(2)
        library.holdsLists = true
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("it lists") { library.isHoldingAList }

        recognition.stop()
        library.holdsLists = false
        library.releaseLists()

        await waitUntil("it ends") { recognition.phase == .idle }
        XCTAssertFalse(recognition.stoppedEarly)
        XCTAssertTrue(library.reads.isEmpty)
    }

    func testACountTheLibraryCantGiveIsUnavailableAndSoIsARun() async throws {
        let library = Library(2)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        await recognition.refreshCount()
        XCTAssertEqual(recognition.remaining, 2)

        library.failsToList = true
        await recognition.refreshCount()

        XCTAssertEqual(recognition.count, .unavailable)
        XCTAssertNil(recognition.remaining)
        // Nor does a run start without the list, and it says it stopped early.
        recognition.start()
        await waitUntil("it ends") { recognition.phase == .idle }
        XCTAssertTrue(library.reads.isEmpty)
        XCTAssertTrue(recognition.stoppedEarly)
    }

    func testTheCountSaysWhileItIsCountedAndKeepsWhatItSaidUntilANewCountLands() async throws {
        let library = Library(2)
        library.holdsLists = true
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        XCTAssertEqual(recognition.count, .counting, "Until it is counted")
        let first = Task { await recognition.refreshCount() }
        await waitUntil("it lists") { library.isHoldingAList }
        XCTAssertEqual(recognition.count, .counting)
        library.releaseLists()
        await first.value
        XCTAssertEqual(recognition.count, .counted(2))

        let second = Task { await recognition.refreshCount() }
        await waitUntil("it lists again") { library.isHoldingAList }
        XCTAssertEqual(recognition.count, .counted(2))
        library.failsToList = true
        library.releaseLists()
        await second.value

        XCTAssertEqual(recognition.count, .unavailable, "The library couldn't say")
    }

    func testACountAskedForWhileOneIsUnderWayWaitsForThatOne() async throws {
        let library = Library(3)
        library.holdsLists = true
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        // As the page, the window opening and Keeptide becoming active each ask at once.
        let asks = (0..<3).map { _ in Task { await recognition.refreshCount() } }
        await waitUntil("it lists") { library.isHoldingAList }
        try await Task.sleep(for: .milliseconds(50))

        library.releaseLists()

        for ask in asks { await ask.value }
        XCTAssertEqual(library.lists, 1, "Counted once")
        XCTAssertEqual(recognition.count, .counted(3))
        // Asked once it has landed, it counts again.
        library.holdsLists = false
        library.images.removeFirst()
        await recognition.refreshCount()
        XCTAssertEqual(library.lists, 2)
        XCTAssertEqual(recognition.count, .counted(2))
    }

    func testACountThePageStopsWaitingForStillLands() async throws {
        let library = Library(2)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        await recognition.refreshCount()
        library.images.removeFirst()
        library.holdsLists = true
        // As a page left for another cancels its task.
        let page = Task { await recognition.refreshCount() }
        await waitUntil("it lists") { library.isHoldingAList }

        page.cancel()
        library.releaseLists()

        await page.value
        await waitUntil("it is counted") { recognition.count == .counted(1) }
    }

    func testCountingAgainSetsAsideACountThatReadTheLibraryBefore() async throws {
        let library = Library(1)
        library.holdsLists = true
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        // A count lists the library as it was before its saved results were cleared, which left two more images
        // without text.
        let before = Task { await recognition.refreshCount() }
        await waitUntil("it lists") { library.isHoldingAList }
        library.images += Library.images(2)
        let again = Task { await recognition.recount() }
        await waitUntil("it lists again") { library.lists == 2 }
        library.releaseOldestList()
        await before.value
        XCTAssertEqual(library.stoppedLists, 1, "The count set aside stops listing")
        // A count asked for meanwhile waits for the new one.
        let asked = Task { await recognition.refreshCount() }
        try await Task.sleep(for: .milliseconds(50))

        library.releaseLists()

        await again.value
        await asked.value
        XCTAssertEqual(library.lists, 2, "The count asked for waited for the new one")
        XCTAssertEqual(recognition.count, .counted(3), "The new count stands, not the one that read the library before")
    }

    func testACountARunOvertakesChangesNothing() async throws {
        let library = Library(3)
        library.holdsLists = true
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        let counting = Task { await recognition.refreshCount() }
        await waitUntil("it lists") { library.isHoldingAList }
        // Meanwhile a run lists them too, and reads one.
        library.holdsLists = false
        recognition.start()
        await waitUntil("the first is read") { library.reads.count == 1 }
        library.end(.done)
        await waitUntil("the second is read") { library.reads.count == 2 }
        XCTAssertEqual(recognition.remaining, 2)

        library.releaseLists()

        await counting.value
        XCTAssertEqual(recognition.remaining, 2, "What the run counted stands")
        recognition.stop()
        await waitUntil("it ends") { recognition.phase == .idle }
    }

    func testClosingEndsTheRunAndNothingMoreIsReadOrCounted() async throws {
        let library = Library(3)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("the first is read") { library.reads.count == 1 }
        // As the library closing makes the image being read unavailable.
        library.stopEnds = .unavailable

        recognition.close()

        XCTAssertEqual(library.stops, 1)
        await waitUntil("it ends") { recognition.phase == .idle }
        XCTAssertFalse(recognition.stoppedEarly, "The library closed")
        recognition.start()
        XCTAssertEqual(recognition.phase, .idle, "Nothing starts once the library closes")
        await recognition.refreshCount()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(library.lists, 1, "Nor is anything counted, as the run ends or after")
        XCTAssertEqual(library.reads.count, 1)
    }

    func testClosingLeavesTheCountUnderWayUnsaid() async throws {
        let library = Library(3)
        library.holdsLists = true
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        let counting = Task { await recognition.refreshCount() }
        await waitUntil("it lists") { library.isHoldingAList }

        recognition.close()
        library.releaseLists()

        await counting.value
        XCTAssertEqual(recognition.count, .counting)
    }

    func testARunHoldsOffAppNapOnlyWhileItReads() async throws {
        let library = Library(2)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))

        recognition.start()

        await waitUntil("the first is read") { library.reads.count == 1 }
        XCTAssertTrue(library.holdsOffAppNap, "So that it keeps its pace once Settings closes")
        recognition.pause()
        XCTAssertFalse(library.holdsOffAppNap)
        recognition.resume()
        XCTAssertTrue(library.holdsOffAppNap)
        await waitUntil("the first is read again") { library.reads.count == 2 }
        library.powerHold = .lowBattery
        library.end(.done)
        await waitUntil("it waits") { recognition.phase == .paused(.lowBattery) }
        XCTAssertFalse(library.holdsOffAppNap)
        library.powerHold = nil
        await waitUntil("the next is read") { library.reads.count == 3 }
        XCTAssertTrue(library.holdsOffAppNap)
        recognition.stop()
        await waitUntil("it ends") { recognition.phase == .idle }
        XCTAssertFalse(library.holdsOffAppNap)
        XCTAssertEqual(library.appNapHolds, 3, "Once each time it goes on reading")
    }

    func testBackgroundWorkWaitsOnBatteryWhileItIsLowOrInLowPowerMode() {
        XCTAssertNil(BackgroundPower.hold(onBattery: false, lowPowerMode: true, charge: 5), "Plugged in, it goes on")
        XCTAssertNil(BackgroundPower.hold(onBattery: true, lowPowerMode: false, charge: 20))
        XCTAssertEqual(BackgroundPower.hold(onBattery: true, lowPowerMode: false, charge: 19), .lowBattery)
        XCTAssertEqual(BackgroundPower.hold(onBattery: true, lowPowerMode: true, charge: 90), .lowPowerMode)
        XCTAssertEqual(BackgroundPower.hold(onBattery: true, lowPowerMode: true, charge: 10), .lowBattery,
                       "A low battery is said first: plugging in ends both")
        XCTAssertNil(BackgroundPower.hold(onBattery: true, lowPowerMode: false, charge: nil),
                     "A charge that can't be read leaves it to Low Power Mode")
        XCTAssertEqual(BackgroundPower.hold(onBattery: nil, lowPowerMode: true, charge: nil), .lowPowerMode,
                       "Where the power source can't be read, so does Low Power Mode")
        XCTAssertNil(BackgroundPower.hold(onBattery: nil, lowPowerMode: false, charge: nil))
        // Reading this Mac's own power returns, whatever it finds; what it reads is checked on a Mac, not here.
        _ = BackgroundPower.current()
    }

    func testSettingsSaysHowManyImagesHaveNoTextAndHowARunGoes() {
        XCTAssertEqual(ExistingImagesWords.count(.counting), "Counting images without text…")
        XCTAssertEqual(ExistingImagesWords.count(.counted(0)), "Every image has its text extracted.")
        XCTAssertEqual(ExistingImagesWords.count(.counted(1)), "1 image has no extracted text.")
        XCTAssertEqual(ExistingImagesWords.count(.counted(1_412)),
                       "\(1_412.formatted()) images have no extracted text.")
        XCTAssertEqual(ExistingImagesWords.count(.unavailable), "The images without text couldn't be counted.")
        XCTAssertEqual(ExistingImagesWords.stoppedEarly,
                       "Recognition stopped early because the images couldn't be read.")
        XCTAssertEqual(ExistingImagesWords.recognize, "Recognize Existing Images…")
        XCTAssertEqual(ExistingImagesWords.confirmTitle(1), "Recognize the text in 1 image?")
        XCTAssertEqual(ExistingImagesWords.confirmTitle(412), "Recognize the text in 412 images?")
        XCTAssertEqual(ExistingImagesWords.progress(.running, done: 11, total: 412), "Recognizing 12 of 412 images…")
        XCTAssertEqual(ExistingImagesWords.progress(.running, done: 0, total: 1), "Recognizing 1 of 1 image…")
        // Before the run has listed them, there is nothing to count by.
        XCTAssertEqual(ExistingImagesWords.progress(.running, done: 0, total: 0), "Looking for images without text…")
        XCTAssertEqual(ExistingImagesWords.progress(.paused(.person), done: 11, total: 412),
                       "Paused after 11 of 412 images.")
        XCTAssertEqual(ExistingImagesWords.progress(.paused(.person), done: 0, total: 0),
                       "Paused before the first image.")
        XCTAssertEqual(ExistingImagesWords.progress(.paused(.lowBattery), done: 11, total: 412),
                       "Waiting while the battery is low, after 11 of 412 images.")
        XCTAssertEqual(ExistingImagesWords.progress(.paused(.lowBattery), done: 0, total: 0),
                       "Waiting while the battery is low.")
        XCTAssertEqual(ExistingImagesWords.progress(.paused(.lowPowerMode), done: 11, total: 412),
                       "Waiting while Low Power Mode is on, after 11 of 412 images.")
        XCTAssertEqual(ExistingImagesWords.progress(.paused(.lowPowerMode), done: 0, total: 0),
                       "Waiting while Low Power Mode is on.")
    }

    func testStartingWhileItRunsChangesNothing() async throws {
        let library = Library(2)
        let recognition = ExistingImageRecognition(services: library.services, powerCheckInterval: .milliseconds(20))
        recognition.start()
        await waitUntil("the first is read") { library.reads.count == 1 }

        recognition.start()

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(library.reads.count, 1)
        XCTAssertEqual(library.lists, 1, "Listed once")
    }
}

/// A library whose images the test reads by hand: each read waits until the test ends it, and one that is done leaves
/// the images without text. Listing them can be held, and this Mac's power is what the test says.
@MainActor
private final class Library {
    var images: [ContentRef]
    /// What this Mac's power holds work in the background back for; nil while nothing does.
    var powerHold: ExistingImageRecognition.PauseReason?
    var failsToList = false
    /// Whether listing the images waits until `releaseLists()`.
    var holdsLists = false
    /// How the reads under way end as they are stopped.
    var stopEnds = ExistingImageReading.stopped
    private(set) var reads: [ContentRef] = []
    private(set) var layouts: [Bool] = []
    private(set) var stops = 0
    private(set) var lists = 0
    /// How many listings stopped part way, as their count was set aside.
    private(set) var stoppedLists = 0
    /// How many times App Nap was held off, and whether it is now.
    private(set) var appNapHolds = 0
    private(set) var holdsOffAppNap = false
    private var pending: [(ref: ContentRef, continuation: CheckedContinuation<ExistingImageReading, Never>)] = []
    private var heldLists: [CheckedContinuation<Void, Never>] = []

    init(_ count: Int) {
        images = Self.images(count)
    }

    /// Images with no text extracted, each an item of its own.
    static func images(_ count: Int) -> [ContentRef] {
        (0..<count).map { index in
            ContentRef(itemID: ItemID(), facet: .history, version: ContentVersion(),
                       digest: Data(repeating: UInt8(index), count: 32))
        }
    }

    var isHoldingAList: Bool { !heldLists.isEmpty }

    var services: ExistingImageRecognition.Services {
        ExistingImageRecognition.Services(
            images: { [unowned self] in
                self.lists += 1
                // What the library holds as it is asked, as a walk through it lists.
                let listed = self.images
                if self.holdsLists { await withCheckedContinuation { self.heldLists.append($0) } }
                // As the library's walk does between its pages.
                if Task.isCancelled { self.stoppedLists += 1 }
                try Task.checkCancellation()
                if self.failsToList { throw StoreError.snapshotUnavailable }
                return listed
            },
            read: { [unowned self] ref, keepsLineBreaks in await self.read(ref, keepsLineBreaks) },
            stopReading: { [unowned self] in self.stopAll() },
            keepsLineBreaks: { true },
            powerHold: { [unowned self] in self.powerHold },
            avoidAppNap: { [weak self] in
                self?.appNapHolds += 1
                self?.holdsOffAppNap = true
                return { [weak self] in self?.holdsOffAppNap = false }
            }
        )
    }

    func releaseLists() {
        let held = heldLists
        heldLists = []
        held.forEach { $0.resume() }
    }

    /// Lets the listing held longest go on; any others stay held.
    func releaseOldestList() {
        guard !heldLists.isEmpty else { return }
        heldLists.removeFirst().resume()
    }

    private func read(_ ref: ContentRef, _ keepsLineBreaks: Bool) async -> ExistingImageReading {
        reads.append(ref)
        layouts.append(keepsLineBreaks)
        return await withCheckedContinuation { pending.append((ref, $0)) }
    }

    /// Ends the read under way as `reading` says.
    func end(_ reading: ExistingImageReading) {
        guard !pending.isEmpty else { return }
        let (ref, continuation) = pending.removeFirst()
        if reading == .done { images.removeAll { $0 == ref } }
        continuation.resume(returning: reading)
    }

    private func stopAll() {
        stops += 1
        while !pending.isEmpty { end(stopEnds) }
    }
}
