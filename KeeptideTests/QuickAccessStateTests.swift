import AppKit
import CoreGraphics
import ImageIO
import Observation
import UniformTypeIdentifiers
import XCTest
@testable import Keeptide

/// A strip frame in pixels, the way the strip asks for details: points times two.
private let stripFrame = CGSize(width: 328, height: 218)

@MainActor
final class QuickAccessStateTests: XCTestCase {
    func testOpenShowsRecentHistoryNewestFirst() async throws {
        let fixture = try makeFixture()
        try await insert("oldest", at: 1, into: fixture)
        try await insert("middle", at: 2, into: fixture)
        try await insert("newest", at: 3, into: fixture)
        let state = QuickAccessState(services: { fixture.services })

        state.open()
        try await settled(state)

        XCTAssertEqual(state.selection.rows.map(\.title), ["newest", "middle", "oldest"])
        XCTAssertEqual(state.selection.executableSelection, state.selection.rows.first?.ref)
        XCTAssertEqual(state.list, .all)
        XCTAssertFalse(state.favoritesOnly)
    }

    func testRecentHistoryOrdersAndLabelsByTheLaterCopyOrUse() async throws {
        let fixture = try makeFixture()
        let oldUsed = try await insert("old but used now", at: 1, into: fixture)
        _ = try await insert("copied later", at: 3, into: fixture)
        let usedAt = Date(timeIntervalSince1970: 2_000)
        try await use(oldUsed, times: 1, lastAt: usedAt, in: fixture)
        let state = QuickAccessState(services: { fixture.services })

        state.open()
        try await settled(state)

        XCTAssertEqual(state.selection.rows.map(\.title), ["old but used now", "copied later"])
        XCTAssertEqual(state.selection.rows.first?.date, usedAt)
    }

    func testARecentlyUsedClipOutsideTheNewestCopyPageComesBackIntoRecentHistory() async throws {
        let fixture = try makeFixture()
        let oldUsed = try await insert("old but used now", at: 0, into: fixture)
        for index in 1...205 { _ = try await insert("new \(index)", at: Double(index), into: fixture) }
        let usedAt = Date(timeIntervalSince1970: 3_000)
        try await use(oldUsed, times: 1, lastAt: usedAt, in: fixture)
        let state = QuickAccessState(services: { fixture.services })

        state.open()
        try await settled(state)

        XCTAssertEqual(state.selection.rows.count, 200)
        XCTAssertEqual(state.selection.rows.first?.title, "old but used now")
        XCTAssertEqual(state.selection.rows.first?.date, usedAt)
    }

    func testAnEmptyAllTypeFilterKeepsRecentActivityOrderAndItsTime() async throws {
        let fixture = try makeFixture()
        let oldUsed = try await insert("old link", types: link("https://example.com/old"), at: 1, into: fixture)
        _ = try await insert("new link", types: link("https://example.com/new"), at: 3, into: fixture)
        let usedAt = Date(timeIntervalSince1970: 2_000)
        try await use(oldUsed, times: 1, lastAt: usedAt, in: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.toggleKind(.url)
        try await settled(state)

        let recent = state.selection.rows.filter { !$0.isFrequent }
        XCTAssertEqual(recent.map(\.title), ["old link", "new link"])
        XCTAssertEqual(recent.first?.date, usedAt)
    }

    func testSelectedClipCanBeAddedToPasteQueueMoreThanOnce() async throws {
        let fixture = try makeFixture()
        try await insert("queued clip", at: 1, into: fixture)
        let identity = try await fixture.harness.controller.identity()
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { true })
        var services = fixture.services
        services.pasteQueue = queue
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let target = try XCTUnwrap(state.copyTarget)

        let generation = queue.requestGeneration
        await state.enqueueSelection(target, requestGeneration: generation)
        await state.enqueueSelection(target, requestGeneration: generation)

        XCTAssertEqual(queue.entries.count, 2)
        XCTAssertEqual(Set(queue.entries.map(\.id)).count, 2)
        XCTAssertEqual(queue.entries.map(\.ref), [target.ref, target.ref])
        XCTAssertEqual(queue.entries.map(\.storeIdentity), [identity, identity])
        queue.stopAndClear()
        await state.enqueueSelection(target, requestGeneration: generation)
        XCTAssertTrue(queue.entries.isEmpty, "A pending selection cannot repopulate a closed queue.")
    }

    func testClosedQueueRejectsSelectionEvenWhenRequestIsCurrent() async throws {
        let fixture = try makeFixture()
        try await insert("closed queue", at: 1, into: fixture)
        let identity = try await fixture.harness.controller.identity()
        let queue = PasteQueueSession(storeIdentity: identity, isWindowVisible: { false })
        var services = fixture.services
        services.pasteQueue = queue
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let target = try XCTUnwrap(state.copyTarget)

        await state.enqueueSelection(target, requestGeneration: queue.requestGeneration)

        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(queue.phase, .inactive)
    }

    func testMalformedExplicitTemplateNeverFallsThroughToOrdinaryPasteOrCopy() async throws {
        let fixture = try makeFixture()
        let library = LibraryService(controller: fixture.harness.controller)
        let ref = try await library.create(MemoDraft(title: "Broken template", body: "Hello {{ }}", kind: .promptTemplate))
        var services = fixture.services
        services.library = library
        let state = QuickAccessState(services: { services })
        state.open()
        state.setList(.snippets)
        try await settled(state)
        let target = try XCTUnwrap(state.copyTarget)
        XCTAssertEqual(target.ref, ref)
        let before = fixture.board.changeCount

        for delivery in [PasteDelivery.paste, .copy] {
            await state.act(on: target, mode: .original, delivery: delivery)
            XCTAssertEqual(fixture.board.changeCount, before)
            XCTAssertNil(fixture.board.string(forType: .string))
            XCTAssertEqual(state.saveMessage, "Fix the template fields in the snippet editor before using this template.")
        }
    }

    func testWhitespaceOnlyQueryShowsRecentClips() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.setQuery("  \u{200B} ")
        try await settled(state)

        XCTAssertEqual(state.selection.rows.map(\.title), ["beta note", "alpha note"])
    }

    func testAnImageFoundByTheTextRecognizedInItIsMarkedSo() async throws {
        let fixture = try makeFixture()
        /// A synthetic image clip, with the text recognized in it, if any.
        func image(_ title: String, seed: UInt8, at seconds: Double, text: String?, memo: MemoValue? = nil)
            async throws -> ItemValue {
            let capture = try ContentStoreFixtures.capture([[("public.png", Data([1, 2, 3, 4, seed]))]])
            var item = ItemValue(sourceApp: "test.source", title: title, captureID: capture.id, historyEligible: true,
                                 lastCopiedAt: Date(timeIntervalSince1970: 1_000 + seconds), copyCount: 1)
            var memo = memo
            memo?.itemID = item.id
            item.memoID = memo?.id
            try await fixture.harness.commit([.insert(.capture(capture))] + (memo.map { [.insert(.memo($0))] } ?? [])
                                             + [.insert(.item(item))])
            if let text {
                _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
                    GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                                       texts: [.main: text]),
                    for: DerivedTextRequest(source: ContentStoreFixtures.ref(item, capture), operation: .extractText)
                )
            }
            return item
        }
        let found = try await image("Synthetic image", seed: 5, at: 1, text: "Quarterly plan")
        // Found by its title as well, by the note of the snippet saved from it, or a text by its own text: none of
        // them is found in an image's text alone.
        let poster = try await image("Quarterly poster", seed: 6, at: 2, text: "Quarterly sale")
        var snippet = MemoValue(itemID: ItemID(), bodyMode: .inheritedCapture)
        snippet.note = "Quarterly review"
        let noted = try await image("Synthetic photo", seed: 7, at: 3, text: nil, memo: snippet)
        // Found in its text as well as in the snippet's note: in its text all the same.
        var annotated = MemoValue(itemID: ItemID(), bodyMode: .inheritedCapture)
        annotated.note = "Quarterly review"
        let both = try await image("Synthetic scan", seed: 8, at: 4, text: "Quarterly budget", memo: annotated)
        let note = try await insert("Note", body: "Quarterly report", at: 5, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.setQuery("Quarterly")
        try await settled(state)

        let marked = Dictionary(uniqueKeysWithValues: state.selection.rows.map { ($0.ref.itemID, $0.foundInImageText) })
        XCTAssertEqual(marked, [found.id: true, poster.id: false, noted.id: false, both.id: true, note.id: false])
    }

    func testTypingSearchesAndDropsStalePages() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.setQuery("alpha")
        state.setQuery("beta")
        try await settled(state)

        XCTAssertEqual(state.selection.rows.map(\.title), ["beta note"])
    }

    func testKindFilterSearchesWithEmptyQuery() async throws {
        let fixture = try makeFixture()
        let link = Data("https://example.com/synthetic".utf8)
        try await insert("plain words", at: 1, into: fixture)
        try await insert("synthetic link", types: [("public.url", link), ("public.utf8-plain-text", link)], at: 2,
                         into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.toggleKind(.url)
        try await settled(state)

        XCTAssertEqual(state.selection.rows.map(\.kind), [.url])
    }

    func testClearQueryAndFiltersReturnsToRecent() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.setQuery("alpha")
        state.toggleKind(.text)
        state.setList(.snippets)
        try await settled(state)

        state.clearQueryAndFilters()
        try await settled(state)

        XCTAssertEqual(state.query, "")
        XCTAssertEqual(state.kinds, [])
        XCTAssertEqual(state.list, .all)
        XCTAssertEqual(state.selection.rows.map(\.title), ["beta note", "alpha note"])
    }

    func testLibraryUnavailableUntilServicesArrive() async throws {
        let fixture = try makeFixture()
        try await insert("late library", at: 1, into: fixture)
        let box = ServicesBox()
        let state = QuickAccessState(services: { box.services })

        state.open()
        XCTAssertEqual(state.phase, .libraryUnavailable)

        box.services = fixture.services
        state.servicesDidChange()
        try await settled(state)

        XCTAssertEqual(state.phase, .results)
        XCTAssertEqual(state.selection.rows.map(\.title), ["late library"])
    }

    func testSearchUnavailableKeepsRecentClipsBrowsable() async throws {
        let fixture = try makeFixture(search: SearchService(index: nil, status: SearchIndexStatus(.unavailable)))
        try await insert("alpha note", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.title), ["alpha note"])
        XCTAssertNil(state.indexNotice)

        state.setQuery("alpha")
        try await settled(state)

        XCTAssertEqual(state.indexNotice, .searchUnavailable)
        XCTAssertEqual(state.selection.rows, [])
    }

    func testCopySelectionWritesTheBoardAndCallsOnCopied() async throws {
        let fixture = try makeFixture()
        try await insert("copy me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let copied = CallCounter()
        state.onCompleted = { _ in copied.count += 1 }
        state.open()
        try await settled(state)

        await state.copySelection(.original)

        XCTAssertEqual(fixture.board.string(forType: .string), "copy me")
        XCTAssertEqual(copied.count, 1)
        XCTAssertNil(state.failure)
    }

    func testCopyBeforeTheFirstPageDoesNothing() async throws {
        let fixture = try makeFixture()
        try await insert("too early", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let copied = CallCounter()
        state.onCompleted = { _ in copied.count += 1 }
        let before = fixture.board.changeCount

        state.open()
        await state.copySelection(.original)

        XCTAssertEqual(fixture.board.changeCount, before)
        XCTAssertEqual(copied.count, 0)
    }

    func testClosedSessionIgnoresLatePagesAndCopies() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        let copied = CallCounter()
        state.onCompleted = { _ in copied.count += 1 }
        state.open()
        try await settled(state)
        let before = fixture.board.changeCount

        state.setQuery("alpha")
        state.close()
        try await Task.sleep(for: .milliseconds(300))
        await state.copySelection(.original)

        XCTAssertEqual(state.selection.rows.map(\.title), ["beta note", "alpha note"])
        XCTAssertNil(state.selection.executableSelection)
        XCTAssertEqual(fixture.board.changeCount, before)
        XCTAssertEqual(copied.count, 0)
    }

    func testRecentRefreshKeepsSelectionWhenANewClipArrives() async throws {
        let fixture = try makeFixture()
        try await insert("older", at: 1, into: fixture)
        try await insert("newer", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        let chosen = state.selection.selection

        try await insert("newest", at: 3, into: fixture)
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 3 }

        XCTAssertEqual(state.selection.selection, chosen)
    }

    func testLoadMoreAppendsTheNextWindow() async throws {
        let fixture = try makeFixture()
        for offset in 0..<70 { try await insert("bulk \(offset)", at: Double(offset), into: fixture) }
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.setQuery("bulk")
        try await settled(state)
        XCTAssertEqual(state.selection.rows.count, 60)
        let first = state.selection.selection

        state.loadMoreIfNeeded(visibleRow: 55)
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 70 }

        XCTAssertEqual(Set(state.selection.rows.map(\.ref)).count, 70)
        XCTAssertEqual(state.selection.selection, first)
    }

    func testActivityRefreshPagesWithinTheSearchLimitAndKeepsTheSelection() async throws {
        let search = OversizedFirstPageSearch(count: 1_020)
        let fixture = try makeFixture(search: search)
        try await insert("real clip", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.toggleKind(.text)
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 1_020 }
        let chosen = try XCTUnwrap(state.selection.rows.last)
        state.select(chosen.id)

        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { search.requests.count == 3 && state.selection.isComplete }

        XCTAssertEqual(search.requests.map(\.limit), [60, 1_000, 20])
        XCTAssertEqual(search.requests.map(\.offset), [0, 0, 1_000])
        XCTAssertEqual(state.selection.rows.count, 1_020)
        XCTAssertEqual(state.selection.selection, chosen.ref)
        XCTAssertEqual(state.phase, .results)
    }

    func testActivityRefreshReadsOneExtraPageForASelectionDisplacedPastTheWindow() async throws {
        let search = DisplacingActivitySearch()
        let fixture = try makeFixture(search: search)
        try await insert("real clip", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.toggleKind(.text)
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 60 }
        let chosen = try XCTUnwrap(state.selection.rows.last)
        state.select(chosen.id)

        search.movePreviouslyUnloadedItemToFront()
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { search.requests.count == 3 && state.selection.rows.count == 61 }

        XCTAssertEqual(search.requests.map(\.limit), [60, 60, 1])
        XCTAssertEqual(search.requests.map(\.offset), [0, 0, 60])
        XCTAssertEqual(state.selection.rows.first?.title, "clip 60")
        XCTAssertEqual(state.selection.selection, chosen.ref)
        XCTAssertEqual(Set(state.selection.rows.map(\.ref)).count, 61)
        XCTAssertFalse(state.hasMoreRows)
    }

    func testFirstActivityBrowseSynchronizesBeforeReadingAndAThrownSyncStillSettles() async throws {
        let search = SynchronizationAwareSearch()
        let fixture = try makeFixture(search: search)
        try await insert("real clip", at: 1, into: fixture)
        var services = fixture.services
        services.synchronizeSearch = { search.markSynchronized() }
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)

        state.toggleKind(.text)
        try await settled(state)

        XCTAssertEqual(search.synchronizations, 1)
        XCTAssertEqual(state.selection.rows.map(\.title), ["used while closed", "newer copy"])

        services.synchronizeSearch = { throw StoreError.closed }
        state.toggleKind(.image)
        try await settled(state)
        XCTAssertEqual(state.phase, .results)
        XCTAssertFalse(state.selection.rows.isEmpty)
    }

    func testPagingStopsOnceAPageAddsNoRows() async throws {
        // A two-letter query is scanned rather than looked up, and each scan of this small index reports its
        // progress once, so the reports count the searches the state makes.
        let scans = ScanCount()
        let fixture = try makeFixture(onScanProgress: { _ in scans.increment() })
        var clips: [ItemValue] = []
        for offset in 0..<61 { clips.append(try await insert("ab \(offset)", at: Double(offset), into: fixture)) }
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.setQuery("ab")
        try await SearchTestSupport.waitUntil { state.phase == .results && state.selection.isComplete }
        XCTAssertEqual(state.selection.rows.count, 60)

        // The one clip left out is copied again and ranks first, so the next page holds only a clip already
        // listed, while the search still counts one match more than the list holds.
        var oldest = clips[0]
        oldest.lastCopiedAt = Date(timeIntervalSince1970: 2_000)
        try await fixture.harness.update(.item(oldest.id), to: .item(oldest))
        try await fixture.harness.consumer.synchronize()
        let searched = scans.count

        for _ in 0..<3 {
            state.loadMoreIfNeeded(visibleRow: 55)
            try await searchesFinished(in: fixture)
        }

        XCTAssertEqual(scans.count, searched + 1, "Once a page adds nothing, the same page is not asked for again")
        XCTAssertEqual(state.selection.rows.count, 60)
        state.close()
    }

    func testHasMoreRowsOnlyWhileASearchHasAnotherPage() async throws {
        let fixture = try makeFixture()
        var clips: [ItemValue] = []
        for offset in 0..<61 { clips.append(try await insert("ab \(offset)", at: Double(offset), into: fixture)) }
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        // Recent clips come in one read, so none follow.
        XCTAssertEqual(state.selection.rows.count, 61)
        XCTAssertFalse(state.hasMoreRows)

        // A search that matched more than its first page has another page to fetch.
        state.setQuery("ab")
        try await SearchTestSupport.waitUntil { state.phase == .results && state.selection.isComplete }
        XCTAssertEqual(state.selection.rows.count, 60)
        XCTAssertTrue(state.hasMoreRows)

        // The clip left out is copied again and ranks first, so the next page adds nothing and paging stops.
        var oldest = clips[0]
        oldest.lastCopiedAt = Date(timeIntervalSince1970: 2_000)
        try await fixture.harness.update(.item(oldest.id), to: .item(oldest))
        try await fixture.harness.consumer.synchronize()
        state.loadMoreIfNeeded(visibleRow: 55)
        try await searchesFinished(in: fixture)

        XCTAssertEqual(state.selection.rows.count, 60)
        XCTAssertFalse(state.hasMoreRows)
        state.close()
    }

    func testPreviewLoadsOnlyForTheCurrentSelection() async throws {
        let fixture = try makeFixture()
        try await insert("first", body: "first body", at: 1, into: fixture)
        try await insert("second", body: "second body", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.togglePreview()
        try await SearchTestSupport.waitUntil { state.preview == .text("second body", isTruncated: false) }
        state.moveSelection(by: 1)

        XCTAssertNil(state.preview, "A preview never shows another row's content while loading")
        try await SearchTestSupport.waitUntil { state.preview == .text("first body", isTruncated: false) }
    }

    func testPreviewDecodesAtMost256KiB() async throws {
        let fixture = try makeFixture()
        try await insert("large", body: String(repeating: "合成文本", count: 500_000), at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.togglePreview()
        try await SearchTestSupport.waitUntil { state.preview != nil }

        guard case .text(let text, let isTruncated)? = state.preview else {
            return XCTFail("Expected a text preview, got \(String(describing: state.preview))")
        }
        XCTAssertTrue(isTruncated)
        XCTAssertLessThanOrEqual(text.utf8.count, 262_144)
    }

    func testCopyOfVanishedClipKeepsPanelOpenWithReason() async throws {
        let fixture = try makeFixture()
        var item = try await insert("doomed", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let copied = CallCounter()
        state.onCompleted = { _ in copied.count += 1 }
        state.open()
        try await settled(state)
        let before = fixture.board.changeCount

        item.historyDeletedAt = Date()
        try await fixture.harness.update(.item(item.id), to: .item(item))
        await state.copySelection(.original)

        XCTAssertEqual(state.failure, .contentUnavailable)
        XCTAssertEqual(copied.count, 0)
        XCTAssertEqual(fixture.board.changeCount, before)
    }

    func testPlainTextCopyOfImageShowsReason() async throws {
        let fixture = try makeFixture()
        try await insert("pixel", types: [("public.png", Data([0x89, 0x50, 0x4E, 0x47]))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        await state.copySelection(.plainText)

        XCTAssertEqual(state.failure, .noPlainText)
    }

    func testCopyFromAClosedSessionDoesNotTouchTheReopenedPanel() async throws {
        let gate = CopyGate()
        let fixture = try makeFixture(readGate: gate)
        try await insert("alpha note", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let copied = CallCounter()
        state.onCompleted = { _ in copied.count += 1 }
        state.open()
        try await settled(state)
        let before = fixture.board.changeCount

        let copy = Task { await state.copySelection(.original) }
        try await SearchTestSupport.waitUntil { await gate.entries == 1 }
        state.close()
        state.open()
        try await settled(state)
        await gate.open()
        await copy.value

        XCTAssertNil(state.failure)
        XCTAssertEqual(copied.count, 0)
        XCTAssertEqual(fixture.board.changeCount, before)
    }

    func testReturnWhileACopyIsInFlightIsIgnored() async throws {
        let gate = CopyGate()
        let fixture = try makeFixture(readGate: gate)
        try await insert("alpha note", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        let first = Task { await state.copySelection(.original) }
        try await SearchTestSupport.waitUntil { await gate.entries == 1 }
        let ignored = expectation(description: "A second copy returns without waiting")
        let second = Task {
            await state.copySelection(.original)
            ignored.fulfill()
        }
        await fulfillment(of: [ignored], timeout: 2)
        await gate.open()
        await first.value
        await second.value

        let entries = await gate.entries
        XCTAssertEqual(entries, 1)
    }

    func testPreviewCollapsesWhenTheSelectionVanishes() async throws {
        let fixture = try makeFixture()
        try await insert("older", at: 1, into: fixture)
        var doomed = try await insert("doomed", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let collapsed = CallCounter()
        state.onPreviewCollapsed = { collapsed.count += 1 }
        state.open()
        try await settled(state)
        state.togglePreview()
        try await SearchTestSupport.waitUntil { state.preview != nil }

        doomed.historyDeletedAt = Date()
        try await fixture.harness.update(.item(doomed.id), to: .item(doomed))
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { state.selection.selectionLost }

        XCTAssertFalse(state.isPreviewExpanded)
        XCTAssertNil(state.preview)
        XCTAssertEqual(collapsed.count, 1)
    }

    func testReopeningDoesNotShowThePreviousSessionsRows() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.setQuery("alpha")
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.title), ["alpha note"])

        state.close()
        state.open()

        XCTAssertEqual(state.selection.rows, [])
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.title), ["beta note", "alpha note"])
    }

    func testNonTextPreviewShowsKnownInformationWithoutReading() async throws {
        // An image is read through the preview service, so this is the case without one.
        let fixture = try makeFixture(withoutPreview: true)
        try await insert("pixel", types: [("public.png", Data([0x89, 0x50, 0x4E, 0x47]))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.togglePreview()

        XCTAssertEqual(state.preview, .info(kind: .image, sourceApp: "test.source"))
    }

    func testStaleUnavailableSearchDoesNotLeaveANoticeOnRecentClips() async throws {
        let fixture = try makeFixture(withoutSearch: true)
        try await insert("alpha note", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.setQuery("a")
        state.setQuery("")
        try await SearchTestSupport.waitUntil { state.phase == .results }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertNil(state.indexNotice)
        XCTAssertEqual(state.phase, .results)
    }

    func testFailedRefreshKeepsTheListedClips() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let rows = state.selection.rows

        try await fixture.harness.close()
        state.recentClipsChanged()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(state.selection.rows, rows)
        XCTAssertEqual(state.phase, .results)
        XCTAssertFalse(state.selection.selectionLost)
    }

    func testCopyUsesTheTargetCapturedAtTheKeyPress() async throws {
        let fixture = try makeFixture()
        try await insert("older", at: 1, into: fixture)
        try await insert("newer", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        let target = try XCTUnwrap(state.copyTarget)
        state.moveSelection(by: 1)
        await state.copy(target, mode: .original)

        XCTAssertEqual(fixture.board.string(forType: .string), "newer")
    }

    func testReopenedPanelCanCopyWhileAnOldCopyFinishes() async throws {
        let gate = CopyGate()
        let fixture = try makeFixture(readGate: gate)
        try await insert("alpha note", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let copied = CallCounter()
        state.onCompleted = { _ in copied.count += 1 }
        state.open()
        try await settled(state)
        let old = Task { await state.copySelection(.original) }
        try await SearchTestSupport.waitUntil { await gate.entries == 1 }
        state.close()
        state.open()
        try await settled(state)

        let fresh = Task { await state.copySelection(.original) }
        try await SearchTestSupport.waitUntil { await gate.entries == 2 }
        await gate.open()
        await old.value
        await fresh.value

        XCTAssertEqual(copied.count, 1)
        XCTAssertEqual(fixture.board.string(forType: .string), "alpha note")
    }

    func testCopyRaisesTheClipInSearchRanking() async throws {
        let fixture = try makeFixture()
        try await insert("deploy two", at: 1, into: fixture)
        try await insert("deploy one", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.setQuery("deploy")
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.title), ["deploy one", "deploy two"])
        let older = try XCTUnwrap(state.selection.rows.last?.ref)

        state.moveSelection(by: 1)
        await state.copySelection(.original)
        let usage = LocalUsageStore(controller: fixture.harness.controller)
        try await SearchTestSupport.waitUntil { try await usage.summaries(for: [older]).count == 1 }
        try await fixture.harness.consumer.synchronize()
        state.close()
        state.open()
        state.setQuery("deploy")
        try await settled(state)

        XCTAssertEqual(state.selection.rows.map(\.title), ["deploy two", "deploy one"])
    }

    func testStatusExplainsAnEmptyListWhileTheIndexRebuilds() {
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: .rebuilding),
                       QuickAccessStatus.Message(text: "No results", detail: "Index is rebuilding — results may be incomplete"))
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: .searchUnavailable),
                       QuickAccessStatus.Message(text: "Search is unavailable — recent clips are still here", detail: nil))
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: nil),
                       QuickAccessStatus.Message(text: "No results", detail: nil))
        XCTAssertEqual(QuickAccessStatus.empty(phase: .loading, notice: nil),
                       QuickAccessStatus.Message(text: "Searching…", detail: nil))
    }

    func testStatusLineAboveRows() {
        XCTAssertEqual(QuickAccessStatus.line(selectionLost: true, phase: .results, isComplete: false),
                       "The selected item is no longer in the results")
        XCTAssertEqual(QuickAccessStatus.line(selectionLost: false, phase: .results, isComplete: false), "Searching…")
        XCTAssertEqual(QuickAccessStatus.line(selectionLost: false, phase: .loading, isComplete: true), "Searching…")
        // With nothing else to say, the toolbar shows Return's hint; a rebuilding index is told under the rows.
        XCTAssertNil(QuickAccessStatus.line(selectionLost: false, phase: .results, isComplete: true))
    }

    func testDetailsLoadForRequestedRowsOnly() async throws {
        let gate = CopyGate()
        await gate.open()
        let fixture = try makeFixture(previewGate: gate)
        try await insert("oldest", at: 1, into: fixture)
        try await insert("middle", body: "middle body", at: 2, into: fixture)
        try await insert("newest", body: "newest body here", at: 3, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let refs = state.selection.rows.map(\.ref)

        state.loadDetails(for: [refs[0], refs[1]], frameSize: stripFrame)
        try await SearchTestSupport.waitUntil { state.details.count == 2 }

        XCTAssertEqual(state.details[refs[0]]?.excerpt, "newest body here")
        XCTAssertEqual(state.details[refs[1]]?.characterCount, 11)
        XCTAssertNil(state.details[refs[2]])
        let reads = await gate.entries
        XCTAssertEqual(reads, 2, "The row that was not requested is never read")
    }

    func testDetailsForRowsNoLongerShownAreDropped() async throws {
        let gate = CopyGate()
        let fixture = try makeFixture(previewGate: gate)
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let beta = try XCTUnwrap(state.selection.rows.first?.ref)
        let alpha = try XCTUnwrap(state.selection.rows.last?.ref)

        // Both reads are held while the query changes, so they finish after the alpha row has left the list.
        state.loadDetails(for: [alpha, beta], frameSize: stripFrame)
        try await SearchTestSupport.waitUntil { await gate.entries == 2 }
        state.setQuery("beta")
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.ref), [beta])
        await gate.open()

        // A detail belongs to its clip, not to the query it was asked for, so the row that stayed gets it.
        try await SearchTestSupport.waitUntil { state.details[beta] != nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(state.details[alpha])
        XCTAssertEqual(Set(state.details.keys), [beta])
    }

    func testDetailsOfALoadedRowGoWhenItLeavesTheList() async throws {
        let gate = CopyGate()
        await gate.open()
        let fixture = try makeFixture(previewGate: gate)
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let beta = try XCTUnwrap(state.selection.rows.first?.ref)
        let alpha = try XCTUnwrap(state.selection.rows.last?.ref)
        state.loadDetails(for: [alpha, beta], frameSize: stripFrame)
        try await SearchTestSupport.waitUntil { state.details.count == 2 }

        state.setQuery("beta")
        try await settled(state)

        XCTAssertEqual(Set(state.details.keys), [beta])
    }

    func testDetailsStopLoadingForRowsNoLongerRequested() async throws {
        let fixture = try makeFixture()
        try await insert("older", at: 1, into: fixture)
        try await insert("newer", at: 2, into: fixture)
        let watch = ReadWatch()
        let services = servicesHolding(watch, in: fixture)
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let newer = try XCTUnwrap(state.selection.rows.first?.ref)
        let older = try XCTUnwrap(state.selection.rows.last?.ref)
        await watch.choose(newer)

        state.loadDetails(for: [newer], frameSize: stripFrame)
        try await SearchTestSupport.waitUntil { await watch.waiting == 1 }
        state.loadDetails(for: [older], frameSize: stripFrame)

        try await SearchTestSupport.waitUntil { await watch.cancelled == 1 }
        try await SearchTestSupport.waitUntil { state.details[older] != nil }
        XCTAssertNil(state.details[newer])
    }

    func testClosingCancelsDetailLoads() async throws {
        let fixture = try makeFixture()
        try await insert("done", at: 1, into: fixture)
        try await insert("stuck", at: 2, into: fixture)
        let watch = ReadWatch()
        let services = servicesHolding(watch, in: fixture)
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let stuck = try XCTUnwrap(state.selection.rows.first?.ref)
        let done = try XCTUnwrap(state.selection.rows.last?.ref)
        await watch.choose(stuck)
        state.loadDetails(for: [done, stuck], frameSize: stripFrame)
        try await SearchTestSupport.waitUntil { state.details[done] != nil }
        try await SearchTestSupport.waitUntil { await watch.waiting == 1 }

        state.close()

        try await SearchTestSupport.waitUntil { await watch.cancelled == 1 }
        XCTAssertTrue(state.details.isEmpty, "Closing drops the details that were already loaded")
    }

    func testDetailsAreReadTwoAtATimeNearestTheMiddleFirst() async throws {
        let fixture = try makeFixture()
        for offset in 0..<5 { try await insert("clip \(offset)", at: Double(offset), into: fixture) }
        let gate = DetailGate()
        let repository = ContentRepository(controller: fixture.harness.controller)
        var gated = fixture.services
        gated.preview = PreviewService(read: { ref in
            await gate.enter(ref)
            return try await repository.read(ref)
        })
        let services = gated
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let refs = state.selection.rows.map(\.ref)
        XCTAssertEqual(refs.count, 5)
        // The way the strip asks: the clip in the middle first, then outward.
        let nearestFirst = [refs[2], refs[1], refs[3], refs[0], refs[4]]

        state.loadDetails(for: nearestFirst, frameSize: stripFrame)

        // The two nearest the middle are read first.
        try await SearchTestSupport.waitUntil { await gate.started.count >= 2 }
        var started = await gate.started
        XCTAssertEqual(Set(started), Set(nearestFirst.prefix(2)))
        // Each read that returns starts the next nearest, and no other read starts meanwhile.
        for (index, next) in nearestFirst.dropFirst(2).enumerated() {
            await gate.release(started[index])
            try await SearchTestSupport.waitUntil { await gate.started.count == 3 + index }
            started = await gate.started
            XCTAssertEqual(started.last, next)
        }
        await gate.releaseAll()
        try await SearchTestSupport.waitUntil { state.details.count == 5 }
        let mostAtOnce = await gate.mostAtOnce
        XCTAssertEqual(mostAtOnce, 2, "Never more than two reads at once")
        state.close()
    }

    func testTheSearchIsOpenWhileItHasAQueryOrOnceUnfolded() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        XCTAssertFalse(state.isSearchExpanded, "The panel opens with the search folded")

        // A query holds the search open; without one it folds again.
        state.setQuery("alpha")
        XCTAssertTrue(state.isSearchExpanded)
        state.setQuery("")
        XCTAssertFalse(state.isSearchExpanded)

        // A filter alone does not open it.
        state.toggleKind(.text)
        XCTAssertFalse(state.isSearchExpanded)
        state.toggleKind(.text)

        // Unfolded by hand, it stays open with or without a query, until it is folded.
        state.unfoldSearch()
        XCTAssertTrue(state.isSearchExpanded)
        state.setQuery("alpha")
        state.setQuery("")
        XCTAssertTrue(state.isSearchExpanded)
        state.foldSearch()
        XCTAssertFalse(state.isSearchExpanded)

        // Each time the panel opens, the search starts folded again.
        state.unfoldSearch()
        state.close()
        state.open()
        XCTAssertFalse(state.isSearchExpanded)
        try await settled(state)
    }

    func testClearingQueryAndFiltersFoldsTheSearch() async throws {
        let fixture = try makeFixture()
        try await insert("alpha note", at: 1, into: fixture)
        try await insert("beta note", at: 2, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let chosen = state.selection.selection

        // Folding an open search with nothing in it does not search again.
        state.unfoldSearch()
        state.foldSearch()
        XCTAssertEqual(state.phase, .results, "Folding an empty search does not search again")
        XCTAssertEqual(state.selection.selection, chosen)

        state.unfoldSearch()
        state.setQuery("alpha")
        state.toggleKind(.text)
        try await settled(state)
        state.clearQueryAndFilters()
        try await settled(state)

        XCTAssertFalse(state.isSearchExpanded)
        XCTAssertEqual(state.query, "")
        XCTAssertEqual(state.kinds, [])
        XCTAssertEqual(state.selection.rows.map(\.title), ["beta note", "alpha note"])
    }

    // MARK: Text in an image

    func testShowingTheTextInAnImageOpensItsColumnAndRecognizesItOnce() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let ref = try XCTUnwrap(state.selection.selection)

        state.showTextInImage()

        XCTAssertTrue(state.isPreviewExpanded)
        XCTAssertEqual(state.resultColumn, .text)
        XCTAssertEqual(state.textColumnRef, ref)
        let engine = try await startedSource(recognizer, 0)
        try await SearchTestSupport.waitUntil {
            if case .recognizing? = state.textColumn { return true }
            return false
        }
        engine.send(.started(GenerationInfo(engine: "On this Mac")), .delta("Quarterly plan"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Quarterly plan", keepsLineBreaks: true, status: .complete)
        }
        XCTAssertEqual(recognizer.layouts, [true], "Line breaks are kept unless the person chose otherwise")

        state.showTextInImage()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts.count, 1, "What was made is shown, not made again")
    }

    func testTextKeptFromBeforeShowsWithoutRecognizingAgain() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let ref = try XCTUnwrap(state.selection.selection)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Kept from before"]),
            for: DerivedTextRequest(source: ref, operation: .extractText, keepsLineBreaks: true))

        state.showTextInImage()

        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Kept from before", keepsLineBreaks: true, status: .complete)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [])
    }

    func testOnlyAnImageHasATextColumn() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Plain words", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.showTextInImage()

        XCTAssertNil(state.resultColumn)
        XCTAssertFalse(state.isPreviewExpanded)
        XCTAssertNil(state.textColumn)
        XCTAssertEqual(recognizer.layouts, [])
    }

    func testTheColumnFollowsTheSelectionWithoutRecognizingOnItsOwn() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Older", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Notes", at: 2, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 3, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")), .delta("Newer text"),
                                                    .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Newer text", keepsLineBreaks: true, status: .complete)
        }

        // Text has no column yet: its preview shows alone in the split card, which stays where it is, and the column
        // is still chosen for the next image.
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Notes")
        XCTAssertEqual(state.resultColumn, .text)
        XCTAssertTrue(state.isPreviewSplit)
        XCTAssertNil(state.textColumnRef)
        XCTAssertNil(state.textColumn)
        state.moveSelection(by: 1)
        let older = try XCTUnwrap(state.selection.selection)
        XCTAssertEqual(state.textColumnRef, older)
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }
        XCTAssertEqual(recognizer.layouts.count, 1, "Nothing is recognized until the person asks")

        state.extractText()
        _ = try await startedSource(recognizer, 1)
    }

    func testMovingToAnImageWhoseTextWasKeptShowsItWithoutFirstOfferingToExtract() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Older", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let older = try XCTUnwrap(state.selection.rows.last?.ref)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Kept from before"]),
            for: DerivedTextRequest(source: older, operation: .extractText, keepsLineBreaks: true))
        state.showTextInImage()
        _ = try await startedSource(recognizer, 0)

        state.moveSelection(by: 1)

        // Until the store has said what it kept of the image moved to, the column waits: it never offers to extract
        // text that was kept.
        XCTAssertEqual(state.textColumnRef, older)
        XCTAssertEqual(state.textColumn, .loading)
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Kept from before", keepsLineBreaks: true, status: .complete)
        }
    }

    func testClosingThePreviewClosesTheColumn() async throws {
        let (fixture, _) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTextInImage()

        state.closeResultColumn()
        XCTAssertNil(state.resultColumn)
        XCTAssertTrue(state.isPreviewExpanded, "Closing the column leaves the preview")
        state.showTextInImage()
        state.togglePreview()

        XCTAssertFalse(state.isPreviewExpanded)
        XCTAssertNil(state.resultColumn)
        XCTAssertNil(state.textColumnRef)
    }

    func testTheImageCardMovedToWhileTheTextColumnIsOpenIsRecognizedUntilItIsLeft() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.extractsTextAutomatically = true
        state.viewedTextDelay = .zero
        state.open()
        try await settled(state)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Newer text"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Newer text", keepsLineBreaks: true, status: .complete)
        }

        // Moved to while the column is open, an image with no text is read in the background, and the column shows it
        // being read, though its card says nothing of it.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)

        let viewed = try await startedSource(recognizer, 1)
        let earlier = try XCTUnwrap(state.selection.selectedRow)
        XCTAssertEqual(derivedText.job(for: earlier.ref, operation: .extractText)?.priority, .viewed)
        guard case .recognizing? = state.textColumn else { return XCTFail("The column shows it being read") }
        XCTAssertNil(state.textMark(for: earlier))
        // Left, it stops, and nothing of it is kept or said.
        XCTAssertEqual(state.moveSelection(by: -1), .moved)
        try await SearchTestSupport.waitUntil { viewed.wasCancelled }
        try await SearchTestSupport.waitUntil { derivedText.job(for: earlier.ref, operation: .extractText) == nil }
        XCTAssertNil(derivedText.outcome(for: earlier.ref, operation: .extractText))
        // So it does as the column closes.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        let again = try await startedSource(recognizer, 2)
        state.closeResultColumn()
        try await SearchTestSupport.waitUntil { again.wasCancelled }
    }

    func testAnImageCardMovedToIsRecognizedOnlyWhereExtractTextAutomaticallyIsOnAndNothingWasKept() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Earliest", types: [("public.png", try png(width: 40, height: 30))], at: 0, into: fixture)
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.viewedTextDelay = .zero
        state.open()
        try await settled(state)
        let earlier = try XCTUnwrap(state.selection.rows.first { $0.title == "Earlier" })
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Newer text"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Newer text", keepsLineBreaks: true, status: .complete)
        }

        // Off, an image moved to has its text extracted only when asked.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(1), "Off, text is extracted only when asked")

        // On, an image with text kept from before shows it, and isn't read again.
        XCTAssertEqual(state.moveSelection(by: -1), .moved)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Kept text"]),
            for: DerivedTextRequest(source: earlier.ref, operation: .extractText, keepsLineBreaks: true))
        state.extractsTextAutomatically = true
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Kept text", keepsLineBreaks: true, status: .complete)
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(1))
        // Nor is an image moved to while the preview shows without the text column.
        state.closeResultColumn()
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        XCTAssertEqual(state.selection.selectedRow?.title, "Earliest")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(recognizer.source(1))
    }

    func testTextThePersonAsksForAndStopsIsntRecognizedInTheBackgroundAfter() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.extractsTextAutomatically = true
        state.viewedTextDelay = .milliseconds(300)
        state.open()
        try await settled(state)

        // ⇧⌘T opens the column on the image and asks for its text, and the person stops it at once.
        state.showTextInImage()
        _ = try await startedSource(recognizer, 0)
        state.stopTextRecognition()

        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(recognizer.source(1), "What the person stopped isn't recognized in the background")
        XCTAssertEqual(state.textColumn, .notStarted)
    }

    func testTextThePersonAsksForOnACardMovedToIsTheirsWhileItShows() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.extractsTextAutomatically = true
        state.viewedTextDelay = .milliseconds(300)
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Newer text"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Newer text", keepsLineBreaks: true, status: .complete)
        }
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }

        // Before it is read in the background, the person asks for its text with Extract Text, then stops it.
        state.extractText()
        _ = try await startedSource(recognizer, 1)
        state.stopTextRecognition()

        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(recognizer.source(2), "What the person stopped isn't recognized in the background")
    }

    func testAnImageCardOnlyPassedOverIsntRecognized() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.extractsTextAutomatically = true
        state.viewedTextDelay = .milliseconds(300)
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Newer text"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Newer text", keepsLineBreaks: true, status: .complete)
        }

        // Moving through the list, an image shown only for a moment costs nothing, even once what it kept is read.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.moveSelection(by: -1), .moved)

        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(recognizer.source(1))
        // One that stays is read once it has shown a moment.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        _ = try await startedSource(recognizer, 1)
    }

    func testAListThatLeavesTheImageCardStopsItsRecognition() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.extractsTextAutomatically = true
        state.viewedTextDelay = .zero
        state.open()
        try await settled(state)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)
        let earlier = try XCTUnwrap(state.selection.rows.first { $0.title == "Earlier" })
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Newer text"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Newer text", keepsLineBreaks: true, status: .complete)
        }
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        let viewed = try await startedSource(recognizer, 1)

        // A search that finds nothing takes the card away: its recognition stops, and nothing of it is kept.
        state.setQuery("zzzz no synthetic match")

        try await SearchTestSupport.waitUntil { viewed.wasCancelled }
        try await SearchTestSupport.waitUntil { derivedText.job(for: earlier.ref, operation: .extractText) == nil }
        XCTAssertNil(derivedText.outcome(for: earlier.ref, operation: .extractText))
    }

    func testAnImageKeptAsHavingNoTextShowsThatAndIsTriedAgainWhenAskedAgain() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Blank", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let ref = try XCTUnwrap(state.selection.selection)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: ""]),
            for: DerivedTextRequest(source: ref, operation: .extractText))

        // ⇧⌘T shows what was found before, without reading the image again.
        state.showTextInImage()

        try await SearchTestSupport.waitUntil { state.textColumn == .noText }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(recognizer.source(0))
        XCTAssertNil(state.textColumnResult, "Nothing to take")
        // Asked again, it tries again, as Try Again does.
        state.showTextInImage()
        _ = try await startedSource(recognizer, 0)
    }

    func testAnImageTheBackgroundFindsNoTextInWhileItsColumnShowsSaysSoAndIsTriedAgain() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)
        let newer = try XCTUnwrap(state.selection.selectedRow?.ref)
        // The text column is open on the other image, and moves to this one while it is read in the background.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Earlier text"), .finished(.completed))
        derivedText.extractAutomatically(newer, keepingLineBreaks: true)
        let background = try await startedSource(recognizer, 1)
        XCTAssertEqual(state.moveSelection(by: -1), .moved)
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }

        // It finds no text: the column says so, and ⇧⌘T tries again.
        background.send(.started(GenerationInfo(engine: "On this Mac")), .finished(.completed))

        try await SearchTestSupport.waitUntil { state.textColumn == .noText }
        XCTAssertNil(state.textMark(for: try XCTUnwrap(state.selection.selectedRow)))
        state.showTextInImage()
        _ = try await startedSource(recognizer, 2)
    }

    func testAnImageKeptAsHavingNoTextHasItsLanguageToldOnceItsTextIsFound() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR", "de-DE"],
                          statuses: [("de", "fr-FR", .unsupported)])
        let (fixture, recognizer) = try await makeTextFixture(translator: translator)
        try await insert("Sign", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.open()
        try await settled(state)
        try await SearchTestSupport.waitUntil { state.knownTranslationLanguages.count == 4 }
        func note(_ code: String) -> TranslationLanguageMenu.Note? {
            let menu = state.translationLanguageMenu
            return (menu.preferred + menu.others).first { $0.code == code }?.note
        }
        let ref = try XCTUnwrap(state.selection.selection)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: ""]),
            for: DerivedTextRequest(source: ref, operation: .extractText))
        // Kept as having no text, the image has no language to tell yet.
        state.showTextInImage()
        try await SearchTestSupport.waitUntil { state.textColumn == .noText }
        state.readTranslationLanguages()
        try await Task.sleep(for: .milliseconds(200))

        // Tried again, its text is found, in German: its language is told from it.
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(
            .started(GenerationInfo(engine: "On this Mac")),
            .delta("Das Museum ist täglich von neun bis achtzehn Uhr geöffnet, außer am Montag."), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        state.readTranslationLanguages()

        try await SearchTestSupport.waitUntil { note("fr") != nil }
        XCTAssertEqual(note("fr"), .notAvailable)
    }

    func testChangingTheLineBreaksWhileTheTextIsRecognizedInTheBackgroundTakesItOver() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)
        let newer = try XCTUnwrap(state.selection.selectedRow?.ref)
        derivedText.extractAutomatically(newer, keepingLineBreaks: true)
        _ = try await startedSource(recognizer, 0)
        // The text column is open on the other image, and moves to this one while it is read in the background.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        state.showTextInImage()
        try await startedSource(recognizer, 1).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Earlier text"), .finished(.completed))
        _ = try await startedSource(recognizer, 2)
        XCTAssertEqual(state.moveSelection(by: -1), .moved)
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }

        XCTAssertFalse(state.toggleKeepLineBreaks())

        _ = try await startedSource(recognizer, 3)
        XCTAssertEqual(recognizer.layouts.last, false, "In the layout chosen")
        XCTAssertEqual(derivedText.job(for: newer, operation: .extractText)?.priority, .user)
    }

    func testChangingTheLineBreaksRecognizesTheTextAgainInTheNewLayout() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Line one\nline two"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Line one\nline two", keepsLineBreaks: true, status: .complete)
        }
        XCTAssertTrue(state.isKeepLineBreaksOn)

        XCTAssertFalse(state.toggleKeepLineBreaks())

        XCTAssertFalse(state.keepsLineBreaks)
        try await startedSource(recognizer, 1).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Line one line two"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Line one line two", keepsLineBreaks: false, status: .complete)
        }
        XCTAssertFalse(state.isKeepLineBreaksOn)
        XCTAssertEqual(recognizer.layouts, [true, false])
    }

    func testKeepLineBreaksShowsTheLayoutOfTheTextShown() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let ref = try XCTUnwrap(state.selection.selection)
        // Kept from before with its lines joined, while the person's choice now keeps them.
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Joined from before"]),
            for: DerivedTextRequest(source: ref, operation: .extractText, keepsLineBreaks: false))
        state.showTextInImage()
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Joined from before", keepsLineBreaks: false, status: .complete)
        }
        XCTAssertTrue(state.keepsLineBreaks)
        XCTAssertFalse(state.isKeepLineBreaksOn, "The switch shows the text on screen, not the choice")

        // Turning it on lays the text out line by line; the choice already was to.
        XCTAssertTrue(state.toggleKeepLineBreaks())

        _ = try await startedSource(recognizer, 0)
        XCTAssertEqual(recognizer.layouts, [true])
    }

    func testStoppingARecognitionInTheOtherLayoutLeavesTheTextMadeBefore() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Line one\nline two"), .finished(.completed))
        let made = TextColumn.text("Line one\nline two", keepsLineBreaks: true, status: .complete)
        try await SearchTestSupport.waitUntil { state.textColumn == made }
        state.toggleKeepLineBreaks()
        let again = try await startedSource(recognizer, 1)
        again.send(.started(GenerationInfo(engine: "On this Mac")))

        state.stopTextRecognition()

        try await SearchTestSupport.waitUntil { again.wasCancelled }
        try await SearchTestSupport.waitUntil { state.textColumn == made }
    }

    func testAFailedRecognitionInTheOtherLayoutLeavesTheTextMadeBeforeAndSaysSo() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.selectedRow)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Line one\nline two"), .finished(.completed))
        let made = TextColumn.text("Line one\nline two", keepsLineBreaks: true, status: .complete)
        try await SearchTestSupport.waitUntil { state.textColumn == made && state.textColumnResult != nil }
        state.toggleKeepLineBreaks()
        let again = try await startedSource(recognizer, 1)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        again.send(.started(GenerationInfo(engine: "On this Mac")))

        again.end(throwing: failure)

        try await SearchTestSupport.waitUntil { state.textColumn == .failedAgain(made, failure) }
        XCTAssertTrue(state.isTextColumnJustMade, "It is how the latest recognition ended")
        XCTAssertTrue(state.isKeepLineBreaksOn, "The switch shows the layout of the text on screen")
        XCTAssertFalse(state.keepsLineBreaks, "The choice stays the person's")
        XCTAssertEqual(state.textColumnText, "Line one\nline two")
        XCTAssertEqual(state.textColumnResult?.text, "Line one\nline two", "Return still takes the text")
        XCTAssertEqual(state.textMark(for: row), .hasText)

        // ⇧⌘T tries again, in the layout asked for.
        state.showTextInImage()
        _ = try await startedSource(recognizer, 2)
        XCTAssertEqual(recognizer.layouts, [true, false, false])
    }

    func testAFailedRecognitionLeavesTheTextKeptFromBeforeAndSaysSo() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.selectedRow)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Joined from before"]),
            for: DerivedTextRequest(source: row.ref, operation: .extractText, keepsLineBreaks: false))
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 200, height: 200))
        state.showTextInImage()
        let kept = TextColumn.text("Joined from before", keepsLineBreaks: false, status: .complete)
        try await SearchTestSupport.waitUntil { state.textColumn == kept }
        state.toggleKeepLineBreaks()
        let again = try await startedSource(recognizer, 0)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")

        again.end(throwing: failure)

        try await SearchTestSupport.waitUntil { state.textColumn == .failedAgain(kept, failure) }
        XCTAssertTrue(state.isTextColumnJustMade)
        XCTAssertEqual(state.textColumnResult?.text, "Joined from before")
        try await SearchTestSupport.waitUntil { state.textMark(for: row) == .hasText }

        // Shown again, the text kept from before stands: nothing is recognized on its own.
        state.closeResultColumn()
        state.showTextInImage()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recognizer.layouts, [true])
        XCTAssertEqual(state.textColumn, .failedAgain(kept, failure))

        // A recognition stopped since leaves the text, without saying the failure again.
        state.extractText()
        _ = try await startedSource(recognizer, 1)
        state.stopTextRecognition()
        try await SearchTestSupport.waitUntil { state.textColumn == kept }
        XCTAssertFalse(state.isTextColumnJustMade)
    }

    func testTextTheStoreDidntTakeLeavesTheTextKeptFromBeforeAndSaysSo() async throws {
        let (fixture, recognizer) = try await makeTextFixture(keepsUnderAnotherGeneration: true)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.selectedRow)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Joined from before"]),
            for: DerivedTextRequest(source: row.ref, operation: .extractText, keepsLineBreaks: false))
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 200, height: 200))
        state.showTextInImage()
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Joined from before", keepsLineBreaks: false, status: .complete)
        }
        try await SearchTestSupport.waitUntil { state.textMark(for: row) == .hasText }
        state.toggleKeepLineBreaks()

        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Made now"), .finished(.completed))

        // The library didn't take it: as with any failure, the text kept from before stays, and the column says why.
        let kept = TextColumn.text("Joined from before", keepsLineBreaks: false, status: .complete)
        try await SearchTestSupport.waitUntil { state.textColumn == .failedAgain(kept, .contentUnavailable) }
        XCTAssertEqual(state.textColumnResult?.text, "Joined from before")
        XCTAssertEqual(state.textMark(for: row), .hasText)
    }

    // MARK: Translation

    /// A panel over two text clips with an image between them, the newest text first, translating with `translator` for
    /// a person who prefers Simplified Chinese, then English.
    private func makeTranslationPanel(_ translator: ScriptedTranslator) async throws -> (QuickAccessState, Fixture) {
        let (fixture, _) = try await makeTextFixture(translator: translator)
        try await insert("Notes", body: "Second synthetic note.", at: 0, into: fixture)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Quarterly plan", body: "The quarterly plan is due on Friday.", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.open()
        try await settled(state)
        return (state, fixture)
    }

    // MARK: Cloud requests

    /// A translation panel whose person asks for translations as Settings › AI chose their engines: `engine` gives each
    /// request's, and a person is asked before one goes to a cloud model, as Settings says, unless they `answered`
    /// already for Anthropic. Each clip's text is `text`; the key is synthetic. A With menu offers `choices`, and a
    /// provider chosen there gives the engine `chosen` does.
    private func makeCloudPanel(answered: Bool = false, translator: ScriptedTranslator = ScriptedTranslator(),
                                text: @escaping @Sendable (ContentRef) async throws -> String
                                    = { _ in "Synthetic text" },
                                choices: (@MainActor (DerivedTextOperation) -> [RequestEngineOption])? = nil,
                                offers: (@MainActor (DerivedTextOperation) -> Bool)? = nil,
                                chosen: (@MainActor (DerivedTextOperation, ProviderPreset.ID)
                                    -> Result<any ChosenEngine, GenerationError>)? = nil,
                                now: @escaping () -> Date = { Date() },
                                engine: @escaping @MainActor (DerivedTextOperation)
                                    -> Result<(any ChosenEngine)?, GenerationError>)
        async throws -> (QuickAccessState, CloudModelPreferences) {
        let (consent, preferences) = try await makeConsent(answered: answered ? [.text] : [])
        let (made, _) = try await makeTextFixture(translator: translator, text: text, consent: consent, now: now)
        var services = made.services
        services.requestEngine = engine
        services.engineChoices = choices
        services.offersEngineChoice = offers
        services.providerEngine = chosen
        let fixture = Fixture(harness: made.harness, board: made.board, services: services)
        try await insert("Notes", body: "Second synthetic note.", at: 0, into: fixture)
        try await insert("Quarterly plan", body: "The quarterly plan is due on Friday.", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] },
                                     now: now)
        state.open()
        try await settled(state)
        return (state, preferences)
    }

    /// What a person is asked before a request goes to a cloud model, from Settings › AI's answers kept in a suite of
    /// the test's own, with Anthropic's key kept: answered already for the kinds of content in `answered`.
    private func makeConsent(answered: [SentContent]) async throws -> (SendConsent, CloudModelPreferences) {
        let suiteName = "QuickAccessStateTests.cloud.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let preferences = CloudModelPreferences(defaults: defaults)
        for content in answered { preferences.remember(content, to: .anthropic) }
        let connections = ProviderConnections(defaults: defaults,
                                              keys: KeychainCredentialStore(keychain: KeychainStandIn()),
                                              list: ProvidersStandIn().list)
        _ = try await connections.keep(ProviderListing(key: APIKey("sk-ant-api03-synthetic-key-for-tests-only-AbCd"),
                                                       provider: .anthropic, models: [], listed: Date()))
        return (SendConsent(preferences: preferences, connections: connections), preferences)
    }

    func testChoosingTheLanguageThatWasTurnedAwayWaitsAndAnotherLanguageGoes() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, now: { clock.now }) {
            .success($0 == .translate ? cloud : nil)
        }
        _ = state.chooseTranslationLanguage("fr")
        try await startedTranslation(cloud.text, 0).end(throwing: ProviderStream.rateLimited(retryAfter: .seconds(20),
                                                                                              by: .anthropic))
        try await SearchTestSupport.waitUntil { state.translationColumn?.isFailed == true }
        XCTAssertEqual(state.tooSoonToTranslate(into: Locale.Language(identifier: "fr")), .seconds(20))
        XCTAssertNil(state.tooSoonToTranslate(into: Locale.Language(identifier: "de")))

        // The language menu's French asks for the same request.
        _ = state.chooseTranslationLanguage("fr")

        XCTAssertEqual(state.translationColumn?.isFailed, true, "Nothing started")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(1))
        // Another language is a new request, which goes.
        _ = state.chooseTranslationLanguage("de")
        _ = try await startedTranslation(cloud.text, 1)
    }

    func testATranslationGoesToTheEngineSettingsChoseForIt() async throws {
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, translator: translator) {
            .success($0 == .translate ? cloud : nil)
        }

        state.showTranslation()

        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertNil(translator.request(0), "Nothing is translated on this Mac")
    }

    func testATranslationThatCantGoSaysWhyInItsColumn() async throws {
        let noKey = ProviderConnections.noKey(for: .anthropic)
        let (state, _) = try await makeCloudPanel { _ in .failure(noKey) }

        state.showTranslation()

        try await SearchTestSupport.waitUntil {
            if case .failed(let error, _)? = state.translationColumn { return error == noKey }
            return false
        }
        XCTAssertNil(state.shownQuestion)
    }

    func testTheColumnAsksBeforeATranslationGoesToACloudModelAndSendsItOnceAnswered() async throws {
        let cloud = SendingImageTranslator()
        let (state, preferences) = try await makeCloudPanel { .success($0 == .translate ? cloud : nil) }

        state.showTranslation()

        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }
        XCTAssertEqual(state.shownQuestion?.title, "Send this text to Anthropic?")
        guard case .asking? = state.translationColumn else {
            return XCTFail("Asking: \(String(describing: state.translationColumn))")
        }
        XCTAssertTrue(state.keepsAnswer, "Don't ask again starts on")
        XCTAssertNil(cloud.text.request(0), "Nothing is sent before the person answers")

        state.answerQuestionByDefault()

        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertNil(state.shownQuestion)
        XCTAssertFalse(preferences.needsAsking(before: .text, to: .anthropic), "The answer is kept")
    }

    func testAnAnswerSentWithDontAskAgainOffIsntKept() async throws {
        let cloud = SendingImageTranslator()
        let (state, preferences) = try await makeCloudPanel { .success($0 == .translate ? cloud : nil) }
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }

        state.setKeepsAnswer(false)
        XCTAssertFalse(state.keepsAnswer)
        state.answerQuestion(send: true)

        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertTrue(preferences.needsAsking(before: .text, to: .anthropic), "Asked again next time")
    }

    func testCancellingTheColumnsQuestionSendsNothing() async throws {
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel { .success($0 == .translate ? cloud : nil) }
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }

        state.answerQuestion(send: false)

        XCTAssertNil(state.shownQuestion)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0))
    }

    func testTextThatLooksLikeAKeyIsCancelledByDefault() async throws {
        let cloud = SendingImageTranslator()
        let key = "sk-" + "ant-api03-" + String(repeating: "q", count: 40)
        let (state, _) = try await makeCloudPanel(text: { _ in "the key is " + key }) {
            .success($0 == .translate ? cloud : nil)
        }
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }
        XCTAssertEqual(state.shownQuestion?.sendIsDefault, false)
        XCTAssertFalse(state.keepsAnswer, "There is no answer to keep for this text")

        state.answerQuestionByDefault()

        XCTAssertNil(state.shownQuestion)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0))
    }

    /// A panel over one image whose person's requests go to the engine `engine` gives each task, asking first as
    /// Settings says, unless they answered already for the kinds of content in `answered`. A provider chosen in a With
    /// menu gives the engine `chosen` does.
    private func makeCloudImagePanel(answered: [SentContent] = [], kept: String? = nil,
                                     choices: (@MainActor (DerivedTextOperation) -> [RequestEngineOption])? = nil,
                                     chosen: (@MainActor (DerivedTextOperation, ProviderPreset.ID)
                                         -> Result<any ChosenEngine, GenerationError>)? = nil,
                                     engine: @escaping @MainActor (DerivedTextOperation)
                                         -> Result<(any ChosenEngine)?, GenerationError>)
        async throws -> (QuickAccessState, ScriptedRecognizer, CloudModelPreferences) {
        let (consent, preferences) = try await makeConsent(answered: answered)
        let (fixture, recognizer) = try await makeTextFixture(consent: consent)
        var services = fixture.services
        services.requestEngine = engine
        services.engineChoices = choices
        services.providerEngine = chosen
        let cloudFixture = Fixture(harness: fixture.harness, board: fixture.board, services: services)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 0,
                         into: cloudFixture)
        let state = QuickAccessState(services: { cloudFixture.services })
        state.open()
        try await settled(state)
        if let kept {
            let ref = try XCTUnwrap(state.selection.selection)
            _ = try await DerivedTextStore(controller: cloudFixture.harness.controller).save(
                GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                                   texts: [.main: kept]),
                for: DerivedTextRequest(source: ref, operation: .extractText))
            // Read with the card's details.
            state.loadDetails(for: [ref], frameSize: CGSize(width: 200, height: 200))
            try await SearchTestSupport.waitUntil { state.keptAnswered[.extractText]?.contains(ref) == true }
        }
        return (state, recognizer, preferences)
    }

    func testTheTextColumnAsksBeforeAnImageGoesToACloudModelAndEachRecognitionGoesThere() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel { _ in .success(cloud) }

        state.showTextInImage()

        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }
        XCTAssertEqual(state.shownQuestion?.title, "Send this image to Anthropic?")
        guard case .asking? = state.textColumn else {
            return XCTFail("Asking: \(String(describing: state.textColumn))")
        }
        XCTAssertNil(cloud.recognizer.source(0))
        state.answerQuestionByDefault()
        try await SearchTestSupport.waitUntil { (cloud.recognizer.source(0)?.startCount ?? 0) > 0 }
        XCTAssertNil(state.shownQuestion)

        // Asked for again, it goes to the same engine, now without asking: the answer was kept.
        state.extractText()

        try await SearchTestSupport.waitUntil { (cloud.recognizer.source(1)?.startCount ?? 0) > 0 }
        XCTAssertNil(recognizer.source(0), "Nothing is recognized on this Mac")
    }

    func testAnImagesTranslationGoesToTheEnginesSettingsChoseForBothTasks() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image]) { _ in .success(cloud) }

        state.showTranslation()

        // A cloud model reads the image, and the translator reads images too: one request reads and translates it.
        _ = try await startedImageTranslation(cloud, 0)
        XCTAssertNil(recognizer.source(0))
    }

    func testAnImagesTextAndItsTranslationGoEachToTheEngineChosenForIt() async throws {
        let reader = SendingImageTranslator()
        let translator = SendingImageTranslator()
        let (state, _, _) = try await makeCloudImagePanel(answered: [.image]) {
            .success($0 == .extractText ? reader : translator)
        }

        state.showTranslation()

        // A cloud model reads the image, so the translator, which reads images, reads and translates it at once.
        _ = try await startedImageTranslation(translator, 0)
        XCTAssertNil(reader.imageRequest(0))
        XCTAssertNil(reader.recognizer.source(0))
    }

    func testEachRequestIsGivenTheEngineAsItIsMade() async throws {
        let cloud = SendingImageTranslator()
        let noKey = ProviderConnections.noKey(for: .anthropic)
        let asked = AskedCount()
        let (state, _) = try await makeCloudPanel(answered: true) { _ in
            asked.note()
            // A key added between the two requests.
            return asked.count == 1 ? .failure(noKey) : .success(cloud)
        }
        state.showTranslation()
        try await SearchTestSupport.waitUntil {
            if case .failed(let error, _)? = state.translationColumn { return error == noKey }
            return false
        }

        state.translate()

        _ = try await startedTranslation(cloud.text, 0)
    }

    func testLayingTheTextOutAnewAsksAgainForTheNewLayout() async throws {
        let cloud = SendingImageTranslator()
        let (state, _, preferences) = try await makeCloudImagePanel { _ in .success(cloud) }
        state.showTextInImage()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }
        let layout = state.isKeepLineBreaksOn
        state.setKeepsAnswer(false)

        state.toggleKeepLineBreaks()

        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }
        XCTAssertFalse(state.keepsAnswer, "Asked again, Don't ask again stays as the person left it")
        state.answerQuestionByDefault()
        try await SearchTestSupport.waitUntil { (cloud.recognizer.source(0)?.startCount ?? 0) > 0 }
        XCTAssertEqual(cloud.recognizer.layouts, [!layout], "Sent in the layout chosen while it was asked about")
        XCTAssertTrue(preferences.needsAsking(before: .image, to: .anthropic), "Nothing was kept")
    }

    func testTheTextInAnImageGoesOnlyToTheEngineChosenForReadingIt() async throws {
        let reader = SendingImageTranslator()
        let translator = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image]) {
            .success($0 == .extractText ? reader : translator)
        }

        state.showTextInImage()
        try await SearchTestSupport.waitUntil { (reader.recognizer.source(0)?.startCount ?? 0) > 0 }
        state.extractText()

        try await SearchTestSupport.waitUntil { (reader.recognizer.source(1)?.startCount ?? 0) > 0 }
        XCTAssertNil(translator.recognizer.source(0))
        XCTAssertNil(recognizer.source(0))
    }

    func testAnImageReadOnThisMacIsTranslatedWithoutSendingTheImage() async throws {
        let translator = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image]) {
            .success($0 == .translate ? translator : nil)
        }

        state.showTranslation()

        // This Mac reads the image first; only its text would go to the cloud model.
        try await SearchTestSupport.waitUntil { (recognizer.source(0)?.startCount ?? 0) > 0 }
        try await SearchTestSupport.waitUntil { state.translationColumn?.isRecognizingText == true }
        XCTAssertEqual(state.translationColumnEngine, .onThisMac, "Named for where the text is read first")
        XCTAssertNil(translator.imageRequest(0))
        XCTAssertNil(translator.recognizer.source(0))
    }

    func testEachCardsQuestionKeepsItsOwnDontAskAgain() async throws {
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel { .success($0 == .translate ? cloud : nil) }
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }
        state.setKeepsAnswer(false)
        let first = state.translationColumnRef

        _ = state.moveSelection(by: 1)
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil && state.translationColumnRef != first }

        XCTAssertTrue(state.keepsAnswer, "Another card's question starts on")
        _ = state.moveSelection(by: -1)
        try await SearchTestSupport.waitUntil { state.translationColumnRef == first && state.shownQuestion != nil }
        XCTAssertFalse(state.keepsAnswer, "The first card's stays as the person left it")
    }

    func testAQuestionUnderTheReviewCardIsntShownOrAnswered() async throws {
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let cloud = SendingImageTranslator()
        let (consent, _) = try await makeConsent(answered: [])
        let (made, _) = try await makeTextFixture(system: fake.system, consent: consent)
        var services = made.services
        services.requestEngine = { .success($0 == .translate ? cloud : nil) }
        let fixture = Fixture(harness: made.harness, board: made.board, services: services)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }

        // The clip itself is taken meanwhile, as a double-click takes it: a command opens the review card in the
        // preview's place.
        try await pressReturn(state)

        XCTAssertNotNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 1)
        XCTAssertNil(state.shownQuestion, "The question isn't on screen")
        XCTAssertFalse(state.keepsAnswer)
        state.answerQuestionByDefault()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0), "Nothing is sent from under the review")
    }

    func testClosingThePanelPutsItsQuestionAway() async throws {
        let cloud = SendingImageTranslator()
        let (consent, _) = try await makeConsent(answered: [])
        let (made, _) = try await makeTextFixture(consent: consent)
        let derivedText = try XCTUnwrap(made.services.derivedText)
        var services = made.services
        services.requestEngine = { .success($0 == .translate ? cloud : nil) }
        let fixture = Fixture(harness: made.harness, board: made.board, services: services)
        try await insert("Quarterly plan", body: "The quarterly plan is due on Friday.", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }
        let ref = try XCTUnwrap(state.translationColumnRef)

        state.close()

        XCTAssertNil(derivedText.question(for: ref, operation: .translate))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(cloud.text.request(0))
    }

    func testTheTranslationColumnNamesTheCloudModelThatMakesItsTranslation() async throws {
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true) { .success($0 == .translate ? cloud : nil) }
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"), "The model chosen, before asking")

        state.showTranslation()

        let source = try await startedTranslation(cloud.text, 0)
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"))
        // Sent, it waits for the provider to take it.
        try await SearchTestSupport.waitUntil {
            guard case .translating(let snapshot, _)? = state.translationColumn else { return false }
            return snapshot.phase == .waiting
        }
        let sending = try XCTUnwrap(state.translationColumn)
        XCTAssertEqual(TranslationColumnWords.subtitle(for: sending, engine: state.translationColumnEngine),
                       "Sending to Claude Haiku 5.5…")
        // Taken, the model is at work, before its first text comes.
        source.send(.started(GenerationInfo(engine: "Claude Haiku 5.5 (2026-10)", model: "claude-haiku-5-5")))
        try await SearchTestSupport.waitUntil { state.translationColumnEngine == .cloud("Claude Haiku 5.5 (2026-10)") }
        let taken = try XCTUnwrap(state.translationColumn)
        XCTAssertEqual(TranslationColumnWords.subtitle(for: taken, engine: state.translationColumnEngine),
                       "Translating with Claude Haiku 5.5 (2026-10)…")
        source.send(.delta("Plan"))
        try await SearchTestSupport.waitUntil {
            guard case .translating(let snapshot, _)? = state.translationColumn else { return false }
            return snapshot.hasText
        }
        let translating = try XCTUnwrap(state.translationColumn)
        XCTAssertEqual(TranslationColumnWords.subtitle(for: translating, engine: state.translationColumnEngine),
                       "Translating with Claude Haiku 5.5 (2026-10)…")
        XCTAssertNil(state.translationColumnUsage, "Nothing is said of it until it is made")
        source.send(.usage(GenerationUsage(inputTokens: 12_000, outputTokens: 1_800)), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5 (2026-10)"), "As the result names it")
        let made = try XCTUnwrap(state.translationColumn)
        XCTAssertEqual(TranslationColumnWords.subtitle(for: made, engine: state.translationColumnEngine),
                       "Translated with Claude Haiku 5.5 (2026-10)")
        XCTAssertEqual(TranslationColumnWords.spokenTitle(engine: state.translationColumnEngine),
                       "Translation, with Claude Haiku 5.5 (2026-10)")
        // What it took, as the model reported it, priced as the list prices the model.
        XCTAssertEqual(state.translationColumnUsage, "13,800 tokens, about $0.002")
    }

    func testATranslationThatWaitedForAnImageNoCloudModelCouldBeAskedToReadIsSaidToBeACloudModels() async throws {
        let noKey = ProviderConnections.noKey(for: .anthropic)
        let (state, recognizer, _) = try await makeCloudImagePanel {
            $0 == .extractText ? .failure(noKey) : .success(nil)
        }

        state.showTranslation()

        try await SearchTestSupport.waitUntil {
            if case .failed? = state.translationColumn { true } else { false }
        }
        guard case .failed(let error, _)? = state.translationColumn else { return XCTFail("Not failed") }
        XCTAssertEqual(error, noKey)
        // The cloud model chosen to read the image couldn't be asked; nothing went anywhere, nor was read on this Mac.
        XCTAssertEqual(state.translationColumnEngine, .cloud(nil))
        XCTAssertNil(recognizer.source(0))
    }

    func testARequestNobodyCouldBeAskedAboutIsNamedForTheModelItWasFor() async throws {
        let luna = SendingImageTranslator(model: CatalogModel(provider: .openAI, id: "gpt-6-luna",
                                                               displayName: "GPT-6 Luna", outputLimit: 8_192))
        let choice = ChosenForTask()
        choice.engine = luna
        let (state, _) = try await makeCloudPanel { .success($0 == .translate ? choice.engine : nil) }

        // Only Anthropic's key is kept: nobody can be asked before the text goes to OpenAI, so nothing goes.
        state.showTranslation()

        try await SearchTestSupport.waitUntil {
            if case .failed? = state.translationColumn { true } else { false }
        }
        choice.engine = nil
        XCTAssertEqual(state.translationColumnEngine, .cloud("GPT-6 Luna"))
        XCTAssertNil(luna.text.request(0))
    }

    func testUseOnThisMacTranslatesHereWhatACloudModelCouldntWhereThePersonIs() async throws {
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, translator: translator) {
            .success($0 == .translate ? cloud : nil)
        }
        state.chooseTranslationLanguage("fr")
        let region = GenerationError(kind: .regionUnavailable, message: "Anthropic isn't available in your region.")
        try await startedTranslation(cloud.text, 0).end(throwing: region)
        try await SearchTestSupport.waitUntil {
            if case .failed? = state.translationColumn { true } else { false }
        }

        state.useOnThisMac()

        // On this Mac, into the language asked for, and so are this text's translations while the panel is open;
        // Settings still chooses the cloud model for other clips.
        _ = try await startedTranslation(translator, 0)
        XCTAssertTrue(translator.request(0)?.target.isSameLanguage(as: Locale.Language(identifier: "fr")) == true)
        state.translate()
        _ = try await startedTranslation(translator, 1)
        XCTAssertNil(cloud.text.request(1))
        state.moveSelection(by: 1)
        state.showTranslation()
        _ = try await startedTranslation(cloud.text, 1)
    }

    func testUseOnThisMacReadsAnImagesTextHereRatherThanSendingTheImageAgain() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image]) { _ in .success(cloud) }
        state.showTranslation()
        let region = GenerationError(kind: .regionUnavailable, message: "Anthropic isn't available in your region.")
        try await startedImageTranslation(cloud, 0).end(throwing: region)
        try await SearchTestSupport.waitUntil { state.translationColumn?.isFailed == true }

        state.useOnThisMac()

        // The image is read on this Mac first; nothing more goes to the cloud model, whatever Settings chooses.
        _ = try await startedSource(recognizer, 0)
        XCTAssertNil(cloud.imageRequest(1))
        XCTAssertNil(cloud.recognizer.source(0))
    }

    func testUseOnThisMacReadsHereTheTextACloudModelCouldntWhereThePersonIs() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image]) {
            .success($0 == .extractText ? cloud : nil)
        }
        state.showTextInImage()
        let region = GenerationError(kind: .regionUnavailable, message: "Anthropic isn't available in your region.")
        try await startedSource(cloud.recognizer, 0).end(throwing: region)
        try await SearchTestSupport.waitUntil {
            if case .failed? = state.textColumn { true } else { false }
        }

        state.useOnThisMac()

        _ = try await startedSource(recognizer, 0)
        XCTAssertNil(cloud.recognizer.source(1))
    }

    // MARK: Choosing an engine for one item

    /// A provider chosen in a With menu: Anthropic's gives `cloud` for `operation`, and no other has a key.
    private func anthropic(_ cloud: SendingImageTranslator, for operation: DerivedTextOperation)
        -> @MainActor (DerivedTextOperation, ProviderPreset.ID) -> Result<any ChosenEngine, GenerationError> {
        { asked, provider in
            asked == operation && provider == .anthropic ? .success(cloud)
                : .failure(ProviderConnections.noKey(for: provider))
        }
    }

    private let overloaded = GenerationError(kind: .overloaded, message: "Anthropic is busy. Try again in a moment.")

    func testExtractTextWithAProviderMakesTheImagesTextThereAgainAndTryAgainGoesThereToo() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image],
                                                                    chosen: anthropic(cloud, for: .extractText)) { _ in
            .success(nil)
        }
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Quarterly plan"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        state.togglePreview()

        // Chosen for the image, Anthropic's model makes its text again, in the column it opens.
        state.extractText(with: .cloud(.anthropic))

        XCTAssertNotNil(state.textColumnRef)
        try await startedSource(cloud.recognizer, 0).end(throwing: overloaded)
        try await SearchTestSupport.waitUntil { state.textColumn?.offersTryAgain == true }
        // Trying again goes there too, whatever Settings chooses.
        state.extractText()
        _ = try await startedSource(cloud.recognizer, 1)
        XCTAssertNil(recognizer.source(1), "Nothing more is recognized on this Mac")
        // This Mac, chosen in turn, makes it here.
        state.extractText(with: .onThisMac)
        _ = try await startedSource(recognizer, 1)
    }

    func testTranslateWithAProviderTranslatesThereAndAnotherLanguageGoesThereToo() async throws {
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, translator: translator,
                                                  chosen: anthropic(cloud, for: .translate)) { _ in .success(nil) }
        let ref = try XCTUnwrap(state.selection.selectedRow?.ref)
        state.extractText(with: .cloud(.anthropic))
        XCTAssertFalse(state.isPreviewExpanded, "A text has no text in an image")

        state.translate(with: .cloud(.anthropic))

        XCTAssertEqual(state.translationColumnRef, ref)
        _ = try await startedTranslation(cloud.text, 0)
        // Another language for the same text goes there too, chosen from the language menu or asked for again.
        state.chooseTranslationLanguage("fr")
        _ = try await startedTranslation(cloud.text, 1)
        state.translate(into: Locale.Language(identifier: "de"))
        _ = try await startedTranslation(cloud.text, 2)
        XCTAssertNil(translator.request(0), "Nothing is translated on this Mac")
        // Another clip's goes where Settings chose.
        state.moveSelection(by: 1)
        state.showTranslation()
        _ = try await startedTranslation(translator, 0)
        XCTAssertNil(cloud.text.request(3))
    }

    func testAnEngineChosenForAClipIsForgottenAsThePanelOpensAgain() async throws {
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, translator: translator,
                                                  chosen: anthropic(cloud, for: .translate)) { _ in .success(nil) }
        state.translate(with: .cloud(.anthropic))
        try await startedTranslation(cloud.text, 0).end(throwing: overloaded)
        try await SearchTestSupport.waitUntil { state.translationColumn?.isFailed == true }

        state.close()
        state.open()
        try await settled(state)
        state.showTranslation()

        _ = try await startedTranslation(translator, 0)
        XCTAssertNil(cloud.text.request(1))
    }

    func testTranslateWithAProviderReadsAnImagesTextWhereSettingsChoseAndSendsOnlyTheText() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.text],
                                                                    chosen: anthropic(cloud, for: .translate)) { _ in
            .success(nil)
        }

        state.translate(with: .cloud(.anthropic))

        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Quarterly plan"), .finished(.completed))
        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertNil(cloud.imageRequest(0), "The image stays here")
        XCTAssertNil(cloud.recognizer.source(0))
    }

    func testAnImagesTextIsReadForItsTranslationWhereItsTextWasChosenToBeMade() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image],
                                                                    chosen: anthropic(cloud, for: .extractText)) { _ in
            .success(nil)
        }
        state.extractText(with: .cloud(.anthropic))
        try await startedSource(cloud.recognizer, 0).end(throwing: overloaded)
        try await SearchTestSupport.waitUntil { state.textColumn?.offersTryAgain == true }

        state.showTranslation()

        _ = try await startedSource(cloud.recognizer, 1)
        XCTAssertNil(recognizer.source(0))
    }

    func testTheItemThatMakesARequestNamesTheCloudModelItGoesTo() async throws {
        let cloud = SendingImageTranslator()
        let options = [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true),
        ]
        let (state, _) = try await makeCloudPanel(answered: true, choices: { $0 == .translate ? options : [] },
                                                  chosen: anthropic(cloud, for: .translate)) {
            .success($0 == .translate ? cloud : nil)
        }
        let row = try XCTUnwrap(state.selection.selectedRow)

        XCTAssertEqual(state.engineOptions(for: .translate), options)
        XCTAssertEqual(state.currentEngine(for: .translate, of: row.ref), .cloud(.anthropic))
        XCTAssertEqual(state.requestDestination(for: .translate, of: row),
                       RequestDestination(models: ["Claude Haiku 5.5"]))
        XCTAssertEqual(state.requestDestination(for: .extractText, of: row), RequestDestination(), "Only this Mac")
        // Chosen for one clip, this Mac makes its translations; another's still go where Settings chose.
        state.translate(with: .onThisMac)
        XCTAssertEqual(state.currentEngine(for: .translate, of: row.ref), .onThisMac)
        XCTAssertEqual(state.requestDestination(for: .translate, of: row), RequestDestination())
        state.moveSelection(by: 1)
        XCTAssertEqual(state.requestDestination(for: .translate, of: state.selection.selectedRow),
                       RequestDestination(models: ["Claude Haiku 5.5"]))
    }

    func testThePanelAsksWhetherThereIsAChoiceWithoutCountingTheEngines() async throws {
        let options = [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true),
                       RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false)]
        let (state, _) = try await makeCloudPanel(choices: { _ in options }, offers: { $0 == .translate }) { _ in
            .success(nil)
        }

        XCTAssertTrue(state.offersEngineChoice(for: .translate))
        XCTAssertFalse(state.offersEngineChoice(for: .extractText), "As it was told, without counting")
    }

    func testEachClipKeepsTheEngineChosenForIt() async throws {
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let settings = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, translator: translator,
                                                  chosen: anthropic(cloud, for: .translate)) {
            .success($0 == .translate ? settings : nil)
        }
        // The first clip is kept on this Mac, then another is sent to Anthropic's model.
        state.translate(with: .onThisMac)
        _ = try await startedTranslation(translator, 0)
        state.moveSelection(by: 1)
        state.translate(with: .cloud(.anthropic))
        _ = try await startedTranslation(cloud.text, 0)

        // Back on the first, another language is still made on this Mac, not where Settings sends translations.
        state.moveSelection(by: -1)
        state.chooseTranslationLanguage("fr")

        _ = try await startedTranslation(translator, 1)
        XCTAssertNil(settings.text.request(0))
        // And the other clip still goes to the model chosen for it.
        state.moveSelection(by: 1)
        state.translate(into: Locale.Language(identifier: "de"))
        _ = try await startedTranslation(cloud.text, 1)
        XCTAssertNil(settings.text.request(0))
    }

    func testTranslatingAnImageOnThisMacReadsItHereWhereverItsTextWasChosenToBeMade() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image],
                                                                    chosen: anthropic(cloud, for: .extractText)) { _ in
            .success(nil)
        }
        state.extractText(with: .cloud(.anthropic))
        try await startedSource(cloud.recognizer, 0).end(throwing: overloaded)
        try await SearchTestSupport.waitUntil { state.textColumn?.offersTryAgain == true }

        state.translate(with: .onThisMac)

        _ = try await startedSource(recognizer, 0)
        XCTAssertNil(cloud.recognizer.source(1), "The image stays on this Mac")
    }

    func testTranslatingAnImageNamesTheModelThatReadsItWhileItsTextIsUnknown() async throws {
        let offered = OfferedEngines()
        let haiku = RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true,
                                        readsImages: true)
        offered.options[.extractText] = [RequestEngineOption(choice: .onThisMac, title: "On This Mac",
                                                             isDefault: false), haiku]
        offered.options[.translate] = [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)]
        let (state, recognizer, _) = try await makeCloudImagePanel(choices: { offered.options[$0] ?? [] }) { _ in
            .success(nil)
        }
        let row = try XCTUnwrap(state.selection.selectedRow)

        // Translated on this Mac, the image goes to the model that reads it first.
        XCTAssertEqual(state.requestDestination(for: .translate, of: row),
                       RequestDestination(models: ["Claude Haiku 5.5"]))
        // Translated by a model that doesn't read images, it goes to both, the reader first.
        let luna = RequestEngineOption(choice: .cloud(.openAI), title: "GPT-6 Luna", isDefault: true)
        offered.options[.translate] = [luna]
        XCTAssertEqual(state.requestDestination(for: .translate, of: row),
                       RequestDestination(models: ["Claude Haiku 5.5", "GPT-6 Luna"]))
        // One that reads images reads and translates it in one request.
        offered.options[.translate] = [RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Sonnet 5.5",
                                                           isDefault: true, readsImages: true)]
        XCTAssertEqual(state.requestDestination(for: .translate, of: row),
                       RequestDestination(models: ["Claude Sonnet 5.5"]))
        // Once its text is known, only the translator gets it.
        offered.options[.translate] = [luna]
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Quarterly plan"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        XCTAssertEqual(state.requestDestination(for: .translate, of: row), RequestDestination(models: ["GPT-6 Luna"]))
        // With this Mac chosen for its text, Extract Text names nothing.
        state.extractText(with: .onThisMac)
        XCTAssertEqual(state.requestDestination(for: .extractText, of: row), RequestDestination())
    }

    func testAnImageTranslatedOnThisMacNamesNothingAndOneThatCantGoSaysWhy() async throws {
        let offered = OfferedEngines()
        offered.options[.extractText] = [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true),
        ]
        offered.options[.translate] = [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
            RequestEngineOption(choice: .cloud(.openAI), title: "OpenAI", isDefault: true,
                                help: "Add an API key for OpenAI in Settings › AI."),
        ]
        let (state, _, _) = try await makeCloudImagePanel(choices: { offered.options[$0] ?? [] }) { _ in .success(nil) }
        let row = try XCTUnwrap(state.selection.selectedRow)

        // A translator that can't be reached ends the request before the image is read: it says why.
        XCTAssertEqual(state.requestDestination(for: .translate, of: row),
                       RequestDestination(models: ["OpenAI"],
                                          unavailable: "Add an API key for OpenAI in Settings › AI."))
        // A reader that can't be reached says why too, where the image would be read first.
        offered.options[.extractText] = [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Anthropic", isDefault: true,
                                help: "Choose which Anthropic model to use in Settings › AI."),
        ]
        offered.options[.translate] = [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)]
        XCTAssertEqual(state.requestDestination(for: .translate, of: row),
                       RequestDestination(unavailable: "Choose which Anthropic model to use in Settings › AI."))
        // Chosen to be translated on this Mac, the image is read here too: nothing is named.
        offered.options[.extractText] = [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true),
        ]
        state.translate(with: .onThisMac)
        XCTAssertEqual(state.requestDestination(for: .translate, of: row), RequestDestination())
    }

    func testTranslatingAnImageWhoseTextWasKeptBeforeNamesOnlyTheTranslator() async throws {
        let offered = OfferedEngines()
        offered.options[.extractText] = [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true),
        ]
        offered.options[.translate] = [RequestEngineOption(choice: .cloud(.openAI), title: "GPT-6 Luna",
                                                           isDefault: true)]
        let (state, _, _) = try await makeCloudImagePanel(kept: "Quarterly plan",
                                                          choices: { offered.options[$0] ?? [] }) { _ in .success(nil) }

        // Its text is translated as it was kept: the image isn't read again.
        XCTAssertEqual(state.requestDestination(for: .translate, of: state.selection.selectedRow),
                       RequestDestination(models: ["GPT-6 Luna"]))
    }

    func testATextNamesNoModelToReadIt() async throws {
        let options: [DerivedTextOperation: [RequestEngineOption]] = [
            .extractText: [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
                           RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true)],
            .translate: [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)],
        ]
        let (state, _) = try await makeCloudPanel(choices: { options[$0] ?? [] }) { _ in .success(nil) }

        XCTAssertEqual(state.requestDestination(for: .translate, of: state.selection.selectedRow), RequestDestination())
    }

    func testAProviderChosenForAClipThatLostItsKeyIsStillNamedAndSaysWhy() async throws {
        let cloud = SendingImageTranslator()
        let offered = OfferedEngines()
        offered.options[.translate] = [
            RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true),
            RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: false),
        ]
        let (state, _) = try await makeCloudPanel(answered: true, choices: { offered.options[$0] ?? [] },
                                                  chosen: { operation, provider in
            offered.options[operation]?.contains { $0.choice == .cloud(provider) } == true ? .success(cloud)
                : .failure(ProviderConnections.noKey(for: provider))
        }) { _ in .success(nil) }
        let row = try XCTUnwrap(state.selection.selectedRow)
        state.translate(with: .cloud(.anthropic))
        _ = try await startedTranslation(cloud.text, 0)

        // Its key removed, Anthropic is offered no more; the clip's requests still go there, and the item says why
        // they can't.
        offered.options[.translate] = [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: true)]

        XCTAssertEqual(state.currentEngine(for: .translate, of: row.ref), .cloud(.anthropic))
        XCTAssertEqual(state.requestDestination(for: .translate, of: row),
                       RequestDestination(models: ["Anthropic"],
                                          unavailable: "Add an API key for Anthropic in Settings › AI."))
    }

    func testTheModelsAnImagesTranslationNamesAreTheOnesItReaches() async throws {
        let reader = SendingImageTranslator()
        let translator = SendingImageTranslator(readsImages: false, model: CatalogModel(
            provider: .anthropic, id: "claude-text-1", displayName: "Claude Text 1", outputLimit: 8_192))
        let options: [DerivedTextOperation: [RequestEngineOption]] = [
            .extractText: [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
                           RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Haiku 5.5", isDefault: true,
                                               readsImages: true)],
            .translate: [RequestEngineOption(choice: .onThisMac, title: "On This Mac", isDefault: false),
                         RequestEngineOption(choice: .cloud(.anthropic), title: "Claude Text 1", isDefault: true)],
        ]
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image, .text],
                                                                    choices: { options[$0] ?? [] }) {
            .success($0 == .extractText ? reader : translator)
        }
        XCTAssertEqual(state.requestDestination(for: .translate, of: state.selection.selectedRow),
                       RequestDestination(models: ["Claude Haiku 5.5", "Claude Text 1"]))

        state.showTranslation()

        // The image goes to the model that reads it, and only its text to the one that translates it.
        try await startedSource(reader.recognizer, 0).send(.started(GenerationInfo(engine: "Claude Haiku 5.5")),
                                                           .delta("Quarterly plan"), .finished(.completed))
        _ = try await startedTranslation(translator.text, 0)
        XCTAssertNil(translator.imageRequest(0))
        XCTAssertNil(translator.recognizer.source(0))
        XCTAssertNil(reader.imageRequest(0))
        XCTAssertNil(recognizer.source(0), "Nothing is read on this Mac")
    }

    func testALayoutChosenWhileTheColumnReadsWhatWasKeptGoesWhereTheImagesTextIsMade() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel(answered: [.image]) {
            .success($0 == .extractText ? cloud : nil)
        }
        state.showTextInImage()
        XCTAssertEqual(state.textColumn, .loading)

        XCTAssertFalse(state.toggleKeepLineBreaks())

        // The recognition asked for goes in the new layout, to the engine the image's text is made with.
        _ = try await startedSource(cloud.recognizer, 0)
        XCTAssertEqual(cloud.recognizer.layouts, [false])
        XCTAssertNil(recognizer.source(0), "Nothing is recognized on this Mac")
    }

    func testAColumnThatOffersToTranslateNamesTheEngineChosenForTheClip() async throws {
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(chosen: anthropic(cloud, for: .translate)) { _ in .success(nil) }
        state.translate(with: .cloud(.anthropic))
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }

        state.answerQuestion(send: false)

        // Nothing was sent: the column offers to translate with the model chosen for the clip, as Translate would.
        XCTAssertNil(cloud.text.request(0))
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"))
    }

    func testTheTextACloudModelReadInAnImageSaysWhatItTook() async throws {
        let cloud = SendingImageTranslator()
        let (state, _, _) = try await makeCloudImagePanel(answered: [.image]) {
            .success($0 == .extractText ? cloud : nil)
        }
        state.showTextInImage()

        try await startedSource(cloud.recognizer, 0).send(
            .started(GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5")), .delta("Quarterly plan"),
            .usage(GenerationUsage(inputTokens: 12_000, outputTokens: 1_800)), .finished(.completed))

        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        XCTAssertEqual(state.textColumnUsage, "13,800 tokens, about $0.002")
    }

    func testAColumnWorkingOnThisMacSaysSo() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)

        state.showTranslation()

        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: GenerationInfo.onThisMac)),
                                                         .delta("翻译"))
        try await SearchTestSupport.waitUntil { state.translationColumn?.isTranslating == true }
        XCTAssertEqual(state.translationColumnEngine, .onThisMac)
        let column = try XCTUnwrap(state.translationColumn)
        XCTAssertEqual(TranslationColumnWords.subtitle(for: column, engine: state.translationColumnEngine),
                       "Translating on this Mac…")
    }

    func testWhatThisMacMakesIsNamedSoWhateverSettingsChoosesNext() async throws {
        let cloud = SendingImageTranslator()
        let choice = ChosenForTask()
        let (state, recognizer, _) = try await makeCloudImagePanel { _ in .success(choice.engine) }
        state.showTextInImage()
        let source = try await startedSource(recognizer, 0)

        // Settings chooses a cloud model for the task while this Mac reads the image, before it says anything.
        choice.engine = cloud

        XCTAssertEqual(state.textColumnEngine, .onThisMac, "Named for what reads it")
        source.send(.started(GenerationInfo(engine: GenerationInfo.onThisMac)), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumn == .noText }
        XCTAssertEqual(state.textColumnEngine, .onThisMac, "Named for what found no text")
        XCTAssertEqual(TextColumnWords.subtitle(for: .noText, engine: state.textColumnEngine), "Recognized on this Mac")
    }

    func testAColumnWhoseRequestCantGoNamesNoModel() async throws {
        let (state, _) = try await makeCloudPanel { _ in .failure(ProviderConnections.noKey(for: .anthropic)) }

        XCTAssertEqual(state.translationColumnEngine, .cloud(nil))
        XCTAssertEqual(TranslationColumnWords.subtitle(for: .notStarted, engine: .cloud(nil)), "With a cloud model")
        XCTAssertEqual(ColumnEngine(named: GenerationInfo.onThisMac), .onThisMac)
        XCTAssertEqual(ColumnEngine(named: nil), .onThisMac)
        XCTAssertEqual(TextColumnWords.subtitle(for: .noText, engine: .onThisMac), "Recognized on this Mac")
    }

    func testAQuestionNamesTheModelItAsksAboutWhateverSettingsChoosesMeanwhile() async throws {
        let haiku = SendingImageTranslator()
        let sonnet = SendingImageTranslator(model: CatalogModel(
            provider: .anthropic, id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", outputLimit: 8_192))
        let choice = ChosenForTask()
        choice.engine = haiku
        let (state, _) = try await makeCloudPanel { .success($0 == .translate ? choice.engine : nil) }
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.shownQuestion != nil }

        // Settings chooses another model for the task while the question waits.
        choice.engine = sonnet

        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"), "The model the question asks about")
        state.answerQuestionByDefault()
        _ = try await startedTranslation(haiku.text, 0)
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"))
        XCTAssertNil(sonnet.text.request(0))
    }

    func testAnImageReadAndTranslatedInOneRequestIsNamedForTheModelItWentTo() async throws {
        let reader = SendingImageTranslator(model: CatalogModel(
            provider: .anthropic, id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", outputLimit: 8_192))
        let cloud = SendingImageTranslator()
        let readsImages = ChosenForTask()
        let translates = ChosenForTask()
        readsImages.engine = reader
        translates.engine = cloud
        let (state, _, _) = try await makeCloudImagePanel(answered: [.image]) {
            .success($0 == .extractText ? readsImages.engine : translates.engine)
        }
        state.showTranslation()
        // The translator reads images: the one request goes to it, and the model chosen to read images gets nothing.
        let source = try await startedImageTranslation(cloud, 0)
        XCTAssertNil(reader.recognizer.source(0))

        // Settings chooses this Mac for both tasks while the request waits for the model to answer.
        readsImages.engine = nil
        translates.engine = nil

        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"), "Named before the model answers")
        source.end(throwing: GenerationError(kind: .keyRejected, message: "Anthropic didn't accept your API key."))
        try await SearchTestSupport.waitUntil {
            if case .failed? = state.translationColumn { true } else { false }
        }
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"), "Named for the model that failed")
    }

    func testAColumnShowingWhatWasKeptNamesWhatMadeItWhateverSettingsChoosesNow() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture) = try await makeTranslationPanel(translator)
        let store = DerivedTextStore(controller: fixture.harness.controller)
        let plan = try XCTUnwrap(state.selection.selectedRow?.ref)
        let screenshot = try XCTUnwrap(state.selection.rows.first { $0.title == "Screenshot" }?.ref)
        let claude = GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5")
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: claude,
                                                    texts: [.main: "Le plan trimestriel est dû vendredi."]),
                                 for: DerivedTextRequest(source: plan, operation: .translate, targetLanguage: "fr"))
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed), info: claude,
                                                    texts: [.main: "Quarterly plan"]),
                                 for: DerivedTextRequest(source: screenshot, operation: .extractText,
                                                         keepsLineBreaks: true))

        // Settings chooses this Mac for both tasks.
        state.showTranslation()

        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"))
        let translated = try XCTUnwrap(state.translationColumn)
        XCTAssertEqual(TranslationColumnWords.subtitle(for: translated, engine: state.translationColumnEngine),
                       "Translated with Claude Haiku 5.5")
        state.closeResultColumn()
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        XCTAssertEqual(state.selection.selectedRow?.ref, screenshot)
        state.showTextInImage()
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Quarterly plan", keepsLineBreaks: true, status: .complete)
        }
        XCTAssertEqual(state.textColumnEngine, .cloud("Claude Haiku 5.5"))
        XCTAssertNil(translator.request(0), "Nothing is made again")
    }

    func testWhileAnImageIsReadInTheBackgroundItsColumnNamesWhereThePersonsRequestWouldGo() async throws {
        let cloud = SendingImageTranslator()
        let (consent, _) = try await makeConsent(answered: [.image])
        let (made, recognizer) = try await makeTextFixture(consent: consent)
        var services = made.services
        services.requestEngine = { .success($0 == .extractText ? cloud : nil) }
        let fixture = Fixture(harness: made.harness, board: made.board, services: services)
        try await insert("Earlier", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 30, height: 40))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)
        let newer = try XCTUnwrap(state.selection.selectedRow?.ref)
        // Read on this Mac in the background, as a copy is.
        derivedText.extractAutomatically(newer, keepingLineBreaks: true)
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: GenerationInfo.onThisMac)))
        // The text column is open on the other image, and moves to this one while it is read in the background.
        XCTAssertEqual(state.moveSelection(by: 1), .moved)
        state.showTextInImage()
        try await SearchTestSupport.waitUntil { (cloud.recognizer.source(0)?.startCount ?? 0) > 0 }
        XCTAssertEqual(state.moveSelection(by: -1), .moved)
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }

        // It offers to extract the text, which goes to the model Settings chose, taking over what this Mac reads.
        XCTAssertEqual(state.textColumnEngine, .cloud("Claude Haiku 5.5"))
    }

    func testAFailedRetryLeavesWhatWasKeptNamedForWhatMadeIt() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture) = try await makeTranslationPanel(translator)
        let ref = try XCTUnwrap(state.selection.selectedRow?.ref)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed),
                               info: GenerationInfo(engine: "Claude Haiku 5.5", model: "claude-haiku-5-5"),
                               texts: [.main: "Le plan trimestriel est dû vendredi."],
                               usage: GenerationUsage(inputTokens: 12_000, outputTokens: 1_800)),
            for: DerivedTextRequest(source: ref, operation: .translate, targetLanguage: "fr"))
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }

        // Translated into another language on this Mac, as Settings now chooses, which fails.
        state.chooseTranslationLanguage("ja")
        try await startedTranslation(translator, 0).end(throwing: GenerationError(
            kind: .engineUnavailable, message: "This text couldn't be translated on this Mac."))
        try await SearchTestSupport.waitUntil {
            if case .failedAgain? = state.translationColumn { true } else { false }
        }

        // What was kept stays beside the failure, named for what made it, with what it took.
        XCTAssertEqual(state.translationColumnEngine, .cloud("Claude Haiku 5.5"))
        XCTAssertEqual(state.translationColumnUsage, "13,800 tokens, about $0.002")
        let column = try XCTUnwrap(state.translationColumn)
        XCTAssertEqual(TranslationColumnWords.subtitle(for: column, engine: state.translationColumnEngine),
                       "Translated with Claude Haiku 5.5")
    }

    func testAnImageWithoutTextIsSaidToBeSoWhereItWasReadNotWhereItWouldBeTranslated() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel { .success($0 == .translate ? cloud : nil) }
        state.showTranslation()

        // This Mac reads the image first, and finds no text: nothing goes to the cloud model.
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: GenerationInfo.onThisMac)),
                                                    .finished(.completed))
        try await SearchTestSupport.waitUntil {
            if case .noTextInImage? = state.translationColumn { true } else { false }
        }

        XCTAssertEqual(state.translationColumnEngine, .onThisMac)
        XCTAssertNil(cloud.text.request(0))
        XCTAssertNil(state.shownQuestion)

        // Asked for in another language, the image known to have no text is said to have none, as this Mac found.
        state.chooseTranslationLanguage("fr")

        try await SearchTestSupport.waitUntil { state.translationColumn == .noTextInImage(into: "fr") }
        XCTAssertEqual(state.translationColumnEngine, .onThisMac)
        XCTAssertNil(cloud.text.request(0))
    }

    func testWhileAnImagesTextIsReadFirstTheColumnIsCalledByWhatIsToTranslateIt() async throws {
        let cloud = SendingImageTranslator()
        let (state, recognizer, _) = try await makeCloudImagePanel { .success($0 == .translate ? cloud : nil) }

        state.showTranslation()

        _ = try await startedSource(recognizer, 0)
        try await SearchTestSupport.waitUntil { state.translationColumn?.isRecognizingText == true }
        // The subtitle names what reads the text; VoiceOver hears the column called by what is to translate it.
        XCTAssertEqual(state.translationColumnEngine, .onThisMac)
        XCTAssertEqual(state.translationColumnTitleEngine, .cloud("Claude Haiku 5.5"))
        XCTAssertEqual(TranslationColumnWords.spokenTitle(engine: state.translationColumnTitleEngine),
                       "Translation, with Claude Haiku 5.5")
    }

    func testChoosingALanguageTranslatesWithTheEngineSettingsChose() async throws {
        let translator = ScriptedTranslator()
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, translator: translator) {
            .success($0 == .translate ? cloud : nil)
        }

        state.chooseTranslationLanguage("fr")

        _ = try await startedTranslation(cloud.text, 0)
        XCTAssertTrue(cloud.text.request(0)?.target.isSameLanguage(as: Locale.Language(identifier: "fr")) == true)
        XCTAssertNil(translator.request(0))
    }

    func testShowingTheTranslationOpensItsColumnAndTranslatesOnce() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)
        let ref = try XCTUnwrap(state.selection.selectedRow?.ref)
        XCTAssertTrue(state.offersTranslation)

        state.showTranslation()

        XCTAssertTrue(state.isPreviewExpanded)
        XCTAssertEqual(state.resultColumn, .translation)
        XCTAssertEqual(state.translationColumnRef, ref)
        let engine = try await startedTranslation(translator, 0)
        XCTAssertTrue(translator.request(0)?.target.isSameLanguage(as: Locale.Language(identifier: "zh-Hans")) == true,
                      "Into the language the person prefers")
        guard case .translating(_, let into)? = state.translationColumn else {
            return XCTFail("Translating: \(String(describing: state.translationColumn))")
        }
        XCTAssertEqual(into, "zh-Hans", "The column names the language it is translating into")
        state.showTranslation()
        engine.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度计划周五截止。"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .translation("季度计划周五截止。", into: "zh-Hans", status: .complete)
        }
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }
        XCTAssertEqual(state.translationColumnText, "季度计划周五截止。")
        XCTAssertEqual(state.translationOriginal, .text("The quarterly plan is due on Friday.", isTruncated: false))
        XCTAssertNil(state.textColumnRef)
        state.showTranslation()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(1), "Translated once")
    }

    func testATranslationKeptFromBeforeShowsWithoutTranslatingAgain() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture) = try await makeTranslationPanel(translator)
        let ref = try XCTUnwrap(state.selection.selectedRow?.ref)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Le plan trimestriel est dû vendredi."]),
            for: DerivedTextRequest(source: ref, operation: .translate, targetLanguage: "fr"))

        state.showTranslation()

        try await SearchTestSupport.waitUntil {
            state.translationColumn == .translation("Le plan trimestriel est dû vendredi.", into: "fr",
                                                    status: .complete)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(0), "Whatever language it is in")
    }

    func testMovingToATextWhoseTranslationWasKeptShowsItWithoutFirstOfferingToTranslate() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture) = try await makeTranslationPanel(translator)
        let notes = try XCTUnwrap(state.selection.rows.first { $0.title == "Notes" }?.ref)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Deuxième note."]),
            for: DerivedTextRequest(source: notes, operation: .translate, targetLanguage: "fr"))
        state.showTranslation()
        _ = try await startedTranslation(translator, 0)

        state.moveSelection(by: 2)

        // Until the store has said what it kept of the text moved to, the column waits: it never offers to translate
        // a text whose translation was kept.
        XCTAssertEqual(state.translationColumnRef, notes)
        XCTAssertEqual(state.translationColumn, .loading)
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .translation("Deuxième note.", into: "fr", status: .complete)
        }
    }

    func testACardSaysNothingOfATranslationMadeInTheBackgroundUntilItIsMade() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR"])
        let (fixture, _) = try await makeTextFixture(translator: translator, text: { _ in
            "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."
        })
        try await insert("Note", body: "Synthetic French note.", at: 0, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.selectedRow)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)

        derivedText.translateAutomatically(row.ref, fixed: nil, lastUsed: "zh-Hans")

        let engine = try await startedTranslation(translator, 0)
        XCTAssertEqual(derivedText.job(for: row.ref, operation: .translate)?.priority, .automatic)
        XCTAssertNil(state.translationMark(for: row), "Nothing is said while it is made in the background")
        engine.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度报告将于周五提交。"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.translationMark(for: row) == .translated(into: "zh-Hans") }
    }

    func testChoosingTheLanguageABackgroundTranslationIsMadeInMakesItThePersons() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR"])
        let (fixture, _) = try await makeTextFixture(translator: translator, text: { _ in
            "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."
        })
        try await insert("Older", body: "Older synthetic note.", at: 0, into: fixture)
        try await insert("Newer", body: "Newer synthetic note.", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.open()
        try await settled(state)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        // The column shows the newer clip's translation, and the older one is translated in the background.
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("较新的笔记。"), .finished(.completed))
        derivedText.translateAutomatically(older.ref, fixed: nil, lastUsed: "zh-Hans")
        _ = try await startedTranslation(translator, 1)
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Older")

        // Chosen in the language menu, the language it is made in makes it the person's: its card says so.
        state.chooseTranslationLanguage("zh-Hans")

        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate)?.priority == .user }
        try await SearchTestSupport.waitUntil {
            if case .translating? = state.translationMark(for: older) { return true }
            return false
        }
    }

    /// Two synthetic text clips, Older and Newer, in a panel that translates automatically, with Newer's translation
    /// shown in the column and made.
    private func makeAutomaticTranslationPanel(_ translator: ScriptedTranslator, translatesAutomatically: Bool = true,
                                               delay: Duration = .zero, lastUsed: String? = nil)
        async throws -> (QuickAccessState, Fixture, DerivedTextCoordinator) {
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR", "ja-JP"])
        let (fixture, _) = try await makeTextFixture(translator: translator, text: { _ in
            "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."
        })
        try await insert("Older", body: "Older synthetic note.", at: 0, into: fixture)
        try await insert("Newer", body: "Newer synthetic note.", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.translatesAutomatically = translatesAutomatically
        state.viewedTranslationDelay = delay
        state.restoreTranslationTarget(lastUsed, fixed: nil)
        state.open()
        try await settled(state)
        let derivedText = try XCTUnwrap(fixture.services.derivedText)
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("较新的笔记。"), .finished(.completed))
        let newer = try XCTUnwrap(state.selection.selectedRow?.ref)
        try await SearchTestSupport.waitUntil {
            guard case .saved? = derivedText.outcome(for: newer, operation: .translate) else { return false }
            return true
        }
        return (state, fixture, derivedText)
    }

    func testWithTheTranslationColumnOpenACardMovedToIsTranslatedInTheBackgroundAndDroppedWhenLeft() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture, derivedText) = try await makeAutomaticTranslationPanel(translator)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })

        // Moved to with the column open, a card with no translation is translated in the background.
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Older")
        let background = try await startedTranslation(translator, 1)
        XCTAssertEqual(derivedText.job(for: older.ref, operation: .translate)?.priority, .viewed)
        XCTAssertNil(state.translationMark(for: older))
        background.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度报告"))

        // Left before it is made, it stops, and nothing of it is kept or said, not even the part made.
        state.moveSelection(by: -1)
        try await SearchTestSupport.waitUntil { background.wasCancelled }
        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate) == nil }
        XCTAssertNil(derivedText.outcome(for: older.ref, operation: .translate))
        XCTAssertNil(state.translationMark(for: older))
        let kept = try await DerivedTextStore(controller: fixture.harness.controller).result(for: older.ref,
                                                                                          operation: .translate)
        XCTAssertNil(kept)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(translator.request(2), "It isn't asked for again")
    }

    func testACardMovedToIsTranslatedIntoTheLanguageLastUsed() async throws {
        let translator = ScriptedTranslator()
        let (state, _, _) = try await makeAutomaticTranslationPanel(translator, lastUsed: "ja")

        state.moveSelection(by: 1)

        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, Locale.Language(identifier: "ja-JP"))
    }

    func testACardOnlyPassedOverIsntTranslated() async throws {
        let translator = ScriptedTranslator()
        let (state, _, _) = try await makeAutomaticTranslationPanel(translator, delay: .milliseconds(300))

        // Moving through the list, a card shown only for a moment costs nothing, even once what it kept is read.
        state.moveSelection(by: 1)
        try await Task.sleep(for: .milliseconds(100))
        state.moveSelection(by: -1)

        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(translator.request(1))
        // One that stays is translated once it has shown a moment.
        state.moveSelection(by: 1)
        _ = try await startedTranslation(translator, 1)
    }

    func testAListThatLeavesTheCardStopsItsTranslationMadeInTheBackground() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture, derivedText) = try await makeAutomaticTranslationPanel(translator)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        state.moveSelection(by: 1)
        let background = try await startedTranslation(translator, 1)
        background.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度报告"))

        // A search that finds nothing takes the card away: its translation stops, and nothing of it is kept.
        state.setQuery("zzzz no synthetic match")

        try await SearchTestSupport.waitUntil { background.wasCancelled }
        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate) == nil }
        XCTAssertNil(derivedText.outcome(for: older.ref, operation: .translate))
        let kept = try await DerivedTextStore(controller: fixture.harness.controller).result(for: older.ref,
                                                                                          operation: .translate)
        XCTAssertNil(kept)
    }

    func testCollapsingThePreviewStopsTheCardsTranslationMadeInTheBackground() async throws {
        let translator = ScriptedTranslator()
        let (state, _, derivedText) = try await makeAutomaticTranslationPanel(translator)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        state.moveSelection(by: 1)
        let background = try await startedTranslation(translator, 1)

        state.togglePreview()

        try await SearchTestSupport.waitUntil { background.wasCancelled }
        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate) == nil }
        XCTAssertNil(derivedText.outcome(for: older.ref, operation: .translate))
    }

    func testATranslationThePersonAsksForOnTheCardGoesOnWhenTheCardIsLeft() async throws {
        let translator = ScriptedTranslator()
        let (state, _, derivedText) = try await makeAutomaticTranslationPanel(translator)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        state.moveSelection(by: 1)
        _ = try await startedTranslation(translator, 1)

        // ⌘T on the card makes it the person's: it goes on once the card is left.
        state.showTranslation()
        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate)?.priority == .user }
        let asked = try await startedTranslation(translator, 2)
        state.moveSelection(by: -1)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(asked.wasCancelled)
        XCTAssertEqual(derivedText.job(for: older.ref, operation: .translate)?.priority, .user)
    }

    func testATranslationMadeForTheCardBeforeItIsLeftIsKeptAndShown() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture, _) = try await makeAutomaticTranslationPanel(translator)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        state.moveSelection(by: 1)

        try await startedTranslation(translator, 1).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("较旧的笔记。"), .finished(.completed))

        try await SearchTestSupport.waitUntil { state.translationMark(for: older) == .translated(into: "zh-Hans") }
        state.moveSelection(by: -1)
        let kept = try await DerivedTextStore(controller: fixture.harness.controller).result(for: older.ref,
                                                                                          operation: .translate)
        XCTAssertEqual(kept?.text, "较旧的笔记。")
    }

    func testACardWhoseTranslationThePersonAskedForFailedIsntTranslatedAgainWhenMovedTo() async throws {
        let translator = ScriptedTranslator()
        let (state, _, derivedText) = try await makeAutomaticTranslationPanel(translator, translatesAutomatically: false)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        state.moveSelection(by: 1)
        state.showTranslation()
        try await startedTranslation(translator, 1).end(throwing: GenerationError(
            kind: .languageNotDownloaded, message: "To translate from French to Chinese on this Mac, download both languages."))
        func failed() -> Bool {
            guard case .failed? = derivedText.outcome(for: older.ref, operation: .translate) else { return false }
            return true
        }
        try await SearchTestSupport.waitUntil { failed() }

        // Moved away and back, what the person was told stays: nothing is tried again in the background.
        state.translatesAutomatically = true
        state.moveSelection(by: -1)
        state.moveSelection(by: 1)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(2))
        XCTAssertTrue(failed())
    }

    func testOnlyATextCardTheTranslationColumnShowsIsTranslatedWhenMovedTo() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR"])
        let (fixture, _) = try await makeTextFixture(translator: translator, text: { _ in
            "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."
        })
        try await insert("Older", body: "Older synthetic note.", at: 0, into: fixture)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Newer", body: "Newer synthetic note.", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.translatesAutomatically = true
        state.viewedTranslationDelay = .zero
        state.open()
        try await settled(state)

        // The preview alone, without the translation column, translates nothing as the selection moves.
        state.togglePreview()
        state.moveSelection(by: 2)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(0))
        // Nor does an image moved to with the column open: its text is recognized only when asked.
        state.moveSelection(by: -2)
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("较新的笔记。"), .finished(.completed))
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Screenshot")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(1))
    }

    func testATranslationThePersonAsksForAndStopsIsntMadeInTheBackgroundAfter() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR"])
        let (fixture, _) = try await makeTextFixture(translator: translator, text: { _ in
            "Le rapport trimestriel est attendu vendredi, avec les chiffres définitifs de chaque équipe."
        })
        try await insert("Note", body: "Synthetic French note.", at: 0, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.translatesAutomatically = true
        state.viewedTranslationDelay = .milliseconds(300)
        state.open()
        try await settled(state)

        // ⌘T opens the column on the text and translates it, and the person stops it before any of it is made.
        state.showTranslation()
        _ = try await startedTranslation(translator, 0)
        state.stopTranslation()

        try await SearchTestSupport.waitUntil { state.translationColumn == .notStarted }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(translator.request(1), "What the person stopped isn't translated in the background")
    }

    func testATranslationThePersonAsksForOnACardMovedToIsTheirsWhileItShows() async throws {
        let translator = ScriptedTranslator()
        let (state, _, _) = try await makeAutomaticTranslationPanel(translator, delay: .milliseconds(300))
        state.moveSelection(by: 1)
        try await SearchTestSupport.waitUntil { state.translationColumn == .notStarted }

        // Before it is translated in the background, the person asks for its translation, then stops it.
        state.translate()
        _ = try await startedTranslation(translator, 1)
        state.stopTranslation()

        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(translator.request(2), "What the person stopped isn't translated in the background")
    }

    func testATranslationThePersonAsksForWhileTheCardIsCheckedIsTheirs() async throws {
        let translator = ScriptedTranslator()
        let (state, _, derivedText) = try await makeAutomaticTranslationPanel(translator)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        // Moved to, the card is checked for translating in the background, which takes a moment.
        translator.holdStatuses()
        state.moveSelection(by: 1)
        try await SearchTestSupport.waitUntil { translator.waitingForStatus == 1 }

        // Meanwhile the person asks for its translation, and stops it.
        state.translate()
        _ = try await startedTranslation(translator, 1)
        state.stopTranslation()
        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate) == nil }
        translator.releaseStatuses()

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(2), "What was checked for the background stops with the person's asking")
    }

    func testACardMovedToIsTranslatedOnlyWhereTranslateAutomaticallyIsOnAndNothingWasKept() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture, _) = try await makeAutomaticTranslationPanel(translator, translatesAutomatically: false)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        state.moveSelection(by: 1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(1), "Off, a card moved to is translated only when asked")

        // On, a card with a translation kept from before shows it, and isn't translated again.
        state.moveSelection(by: -1)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Note gardée."]),
            for: DerivedTextRequest(source: older.ref, operation: .translate, targetLanguage: "fr"))
        state.translatesAutomatically = true
        state.moveSelection(by: 1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(translator.request(1))
    }

    func testClosingTheColumnOrThePanelDropsTheCardsTranslationMadeInTheBackground() async throws {
        let translator = ScriptedTranslator()
        let (state, _, derivedText) = try await makeAutomaticTranslationPanel(translator)
        let older = try XCTUnwrap(state.selection.rows.first { $0.title == "Older" })
        state.moveSelection(by: 1)
        let first = try await startedTranslation(translator, 1)

        // Escape closes the column first: the translation it was making in the background goes.
        state.closeResultColumn()

        try await SearchTestSupport.waitUntil { first.wasCancelled }
        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate) == nil }
        XCTAssertNil(derivedText.outcome(for: older.ref, operation: .translate))
        // So does closing the panel: back on the newer clip, its translation shows again, and the older one is
        // translated in the background once more as it is moved to.
        state.moveSelection(by: -1)
        state.showTranslation()
        state.moveSelection(by: 1)
        _ = try await startedTranslation(translator, 2)
        XCTAssertEqual(derivedText.job(for: older.ref, operation: .translate)?.priority, .viewed)
        state.close()
        try await SearchTestSupport.waitUntil { derivedText.job(for: older.ref, operation: .translate) == nil }
        XCTAssertNil(derivedText.outcome(for: older.ref, operation: .translate))
    }

    func testEachTextCardSaysWhatIsKnownOfItsTranslation() async throws {
        let translator = ScriptedTranslator()
        let (fixture, _) = try await makeTextFixture(translator: translator)
        try await insert("Kept", body: "Kept synthetic note.", at: 0, into: fixture)
        try await insert("Cut off", body: "Cut off synthetic note.", at: 0.5, into: fixture)
        try await insert("Stopped before", body: "Stopped synthetic note.", at: 1, into: fixture)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 2, into: fixture)
        try await insert("Older", body: "Older synthetic note.", at: 3, into: fixture)
        try await insert("Newer", body: "Newer synthetic note.", at: 4, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.open()
        try await settled(state)
        let rows = state.selection.rows
        let store = DerivedTextStore(controller: fixture.harness.controller)
        for (title, phase, text) in [("Kept", GenerationSnapshot.Phase.finished(.completed), "Note gardée."),
                                     ("Cut off", .finished(.truncated), "Note coup"),
                                     ("Stopped before", .stopped(.person), "Note arrê"),
                                     ("Screenshot", .finished(.completed), "Capture gardée.")] {
            let source = try XCTUnwrap(rows.first { $0.title == title }?.ref)
            _ = try await store.save(
                GenerationSnapshot(phase: phase, info: GenerationInfo(engine: "On this Mac"), texts: [.main: text]),
                for: DerivedTextRequest(source: source, operation: .translate, targetLanguage: "fr"))
        }
        func mark(_ title: String) -> StripTranslationMark? {
            rows.first { $0.title == title }.flatMap { state.translationMark(for: $0) }
        }

        // What was kept from before is read with the cards' details: a whole translation, and ones stopped or cut off
        // part way.
        state.loadDetails(for: rows.map(\.ref), frameSize: CGSize(width: 200, height: 200))
        try await SearchTestSupport.waitUntil { mark("Kept") == .translated(into: "fr") }
        XCTAssertEqual(mark("Stopped before"), .stopped)
        XCTAssertEqual(mark("Cut off"), .stopped, "Cut off at its length limit, it is incomplete too")
        XCTAssertEqual(mark("Screenshot"), .translated(into: "fr"), "The translation of an image's text too")
        XCTAssertNil(mark("Newer"))
        XCTAssertNil(mark("Older"))

        // The newest translated, and the older one waiting its turn behind it.
        XCTAssertEqual(state.selection.selectedRow?.title, "Newer")
        state.showTranslation()
        let newer = try await startedTranslation(translator, 0)
        try await SearchTestSupport.waitUntil { mark("Newer") == .translating(into: "zh-Hans") }
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Older")
        state.showTranslation()
        try await SearchTestSupport.waitUntil { mark("Older") == .waiting }

        newer.send(.started(GenerationInfo(engine: "On this Mac")), .delta("较新的笔记。"), .finished(.completed))
        try await SearchTestSupport.waitUntil { mark("Newer") == .translated(into: "zh-Hans") }
        let failure = GenerationError(kind: .engineUnavailable, message: "Translation isn't available on this Mac.")
        let older = try await startedTranslation(translator, 1)
        older.send(.started(GenerationInfo(engine: "On this Mac")))
        older.end(throwing: failure)
        try await SearchTestSupport.waitUntil { mark("Older") == .failed(failure.message) }

        // Translated again and stopped part way: the translation is incomplete.
        state.translate()
        let again = try await startedTranslation(translator, 2)
        again.send(.started(GenerationInfo(engine: "On this Mac")), .delta("较旧"))
        try await SearchTestSupport.waitUntil {
            if case .translating(let snapshot, _)? = state.translationColumn { return snapshot.hasText }
            return false
        }
        state.stopTranslation()
        try await SearchTestSupport.waitUntil { mark("Older") == .stopped }

        // Nothing to translate: no mark.
        state.translate()
        try await startedTranslation(translator, 3).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .finished(.completed))
        try await SearchTestSupport.waitUntil { state.translationColumn == .nothingToTranslate(into: "zh-Hans") }
        XCTAssertNil(mark("Older"))

        // A job under way, and how it ends, come before what was kept: translated whole into another language.
        state.select(try XCTUnwrap(rows.first { $0.title == "Stopped before" }?.id))
        state.translate(into: Locale.Language(identifier: "zh-Hans"))
        let whole = try await startedTranslation(translator, 4)
        try await SearchTestSupport.waitUntil { mark("Stopped before") == .translating(into: "zh-Hans") }
        whole.send(.started(GenerationInfo(engine: "On this Mac")), .delta("停下的笔记。"), .finished(.completed))
        try await SearchTestSupport.waitUntil { mark("Stopped before") == .translated(into: "zh-Hans") }

        // Stopped part way where a whole translation is kept: the store keeps the whole one, and the card says so.
        state.select(try XCTUnwrap(rows.first { $0.title == "Kept" }?.id))
        state.translate(into: Locale.Language(identifier: "ja"))
        let part = try await startedTranslation(translator, 5)
        try await SearchTestSupport.waitUntil { mark("Kept") == .translating(into: "ja") }
        part.send(.started(GenerationInfo(engine: "On this Mac")), .delta("保存"))
        try await SearchTestSupport.waitUntil {
            if case .translating(let snapshot, _)? = state.translationColumn { return snapshot.hasText }
            return false
        }
        state.stopTranslation()
        try await SearchTestSupport.waitUntil { mark("Kept") == .translated(into: "fr") }

        // Translating again fails, and leaves the translation kept from before.
        state.translate(into: Locale.Language(identifier: "ja"))
        try await startedTranslation(translator, 6).end(throwing: failure)
        try await SearchTestSupport.waitUntil { state.translationColumn?.isFailed == true }
        XCTAssertEqual(mark("Kept"), .translated(into: "fr"))

        // Opened again, the card says nothing of that failure before the store has said what it keeps.
        state.close()
        state.open()
        try await settled(state)
        XCTAssertNil(mark("Kept"), "Not failed: a translation kept from before may stand")
        state.loadDetails(for: rows.map(\.ref), frameSize: CGSize(width: 200, height: 200))
        try await SearchTestSupport.waitUntil { mark("Kept") == .translated(into: "fr") }
    }

    func testATranslationMarkSaysTheLanguageAndHowToShowIt() {
        XCTAssertEqual(StripTranslationMark.translated(into: "zh-Hans").help,
                       "Translated to Chinese (Simplified). Press ⌘T to show.")
        XCTAssertEqual(StripTranslationMark.translated(into: nil).help, "Translated. Press ⌘T to show.")
        XCTAssertEqual(StripTranslationMark.translating(into: "fr").help, "Translating to French…")
        XCTAssertEqual(StripTranslationMark.translating(into: nil).help, "Translating…")
        XCTAssertEqual(StripTranslationMark.waiting.help, "Waiting to translate")
        XCTAssertEqual(StripTranslationMark.stopped.help, "Stopped. The translation is incomplete.")
        XCTAssertEqual(StripTranslationMark.failed("Translation isn't available on this Mac.").help,
                       "Translation isn't available on this Mac.")
        // What VoiceOver hears at the end of the card's label.
        XCTAssertEqual(StripTranslationMark.translated(into: "fr").spoken, "translated")
        XCTAssertEqual(StripTranslationMark.translating(into: "fr").spoken, "translating")
        XCTAssertEqual(StripTranslationMark.waiting.spoken, "waiting to translate")
        XCTAssertEqual(StripTranslationMark.stopped.spoken, "translation stopped")
        XCTAssertEqual(StripTranslationMark.failed("Translation isn't available on this Mac.").spoken,
                       "translation failed: Translation isn't available on this Mac.")
    }

    func testTheTranslationColumnFollowsTheSelectionWithoutTranslating() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)
        state.moveSelection(by: -1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Quarterly plan")
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("译文"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }

        // An image's text is translated too: its column offers to, and nothing is recognized or translated.
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Screenshot")
        XCTAssertTrue(state.offersTranslation)
        XCTAssertTrue(state.isPreviewSplit)
        XCTAssertEqual(state.translationColumnRef, state.selection.selectedRow?.ref)
        try await SearchTestSupport.waitUntil { state.translationColumn == .notStarted }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(recognizer.source(0), "Nothing is recognized")

        // Another text shows its column, with nothing translated until asked.
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Notes")
        try await SearchTestSupport.waitUntil { state.translationColumn == .notStarted }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(1))
    }

    /// The panel of `makeTranslationPanel` with the screenshot selected, and the recognizer that reads its text.
    private func makeImageTranslationPanel(_ translator: ScriptedTranslator) async throws
        -> (QuickAccessState, Fixture, ScriptedRecognizer) {
        let (fixture, recognizer) = try await makeTextFixture(translator: translator)
        try await insert("Notes", body: "Second synthetic note.", at: 0, into: fixture)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("Quarterly plan", body: "The quarterly plan is due on Friday.", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.open()
        try await settled(state)
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Screenshot")
        return (state, fixture, recognizer)
    }

    func testAnImagesTranslationRecognizesItsTextFirstThenTranslatesIt() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)
        let row = try XCTUnwrap(state.selection.selectedRow)
        XCTAssertTrue(state.offersTranslation)

        state.showTranslation()

        XCTAssertEqual(state.resultColumn, .translation)
        XCTAssertEqual(state.translationColumnRef, row.ref)
        let recognition = try await startedSource(recognizer, 0)
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .recognizingText(into: "zh-Hans", hasStarted: true)
        }
        XCTAssertTrue(state.canStopTranslation)
        XCTAssertEqual(state.translationOriginal, .image, "The image stands beside its translation")
        // Its card says its text is recognized, and that a translation waits for it.
        XCTAssertEqual(state.textMark(for: row), .recognizing)
        XCTAssertEqual(state.translationMark(for: row), .waiting)
        recognition.send(.started(GenerationInfo(engine: "On this Mac")), .delta("Open daily"), .finished(.completed))

        let translation = try await startedTranslation(translator, 0)
        let request = try XCTUnwrap(translator.request(0))
        let text = try await request.text()
        XCTAssertEqual(text, "Open daily", "The text recognized in the image")
        translation.send(.started(GenerationInfo(engine: "On this Mac")), .delta("每天营业"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .translation("每天营业", into: "zh-Hans", status: .complete)
        }
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }
        XCTAssertEqual(state.translationColumnText, "每天营业")
        XCTAssertEqual(state.textMark(for: row), .hasText)
        XCTAssertEqual(state.translationMark(for: row), .translated(into: "zh-Hans"))
    }

    func testAnImageWithNoTextHasNothingToTranslateAndSaysSo() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)

        state.showTranslation()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .finished(.completed))

        try await SearchTestSupport.waitUntil { state.translationColumn == .noTextInImage(into: "zh-Hans") }
        XCTAssertEqual(state.translationColumn?.endingWords, TextColumnWords.noText)
        XCTAssertTrue(state.isTranslationColumnJustMade, "VoiceOver hears why there is no translation")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(0))
        XCTAssertNil(state.translationMark(for: try XCTUnwrap(state.selection.selectedRow)))
    }

    func testStoppingAnImagesTranslationWhileItsTextIsRecognizedStopsTheRecognition() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)
        state.showTranslation()
        let recognition = try await startedSource(recognizer, 0)
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .recognizingText(into: "zh-Hans", hasStarted: true)
        }

        state.stopTranslation()

        try await SearchTestSupport.waitUntil { recognition.wasCancelled }
        try await SearchTestSupport.waitUntil { state.translationColumn == .notStarted }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(0))
    }

    func testAnImagesTextWaitingItsTurnIsSaidToWaitAndScansOnlyOnceItRuns() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)
        // A text's translation holds this Mac's one lane.
        state.moveSelection(by: -1)
        state.showTranslation()
        let text = try await startedTranslation(translator, 0)
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Screenshot")

        state.showTranslation()

        try await SearchTestSupport.waitUntil {
            state.translationColumn == .recognizingText(into: "zh-Hans", hasStarted: false)
        }
        text.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度计划"), .finished(.completed))
        _ = try await startedSource(recognizer, 0)
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .recognizingText(into: "zh-Hans", hasStarted: true)
        }
    }

    func testAnImagesTextThatCantBeRecognizedIsWhyThereIsNoTranslation() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)
        let row = try XCTUnwrap(state.selection.selectedRow)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 200, height: 200))
        state.showTranslation()

        try await startedSource(recognizer, 0).end(throwing: failure)

        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(failure, asked: "zh-Hans") }
        XCTAssertTrue(state.isTranslationColumnJustMade, "VoiceOver hears why")
        XCTAssertEqual(state.translationColumn?.endingWords, failure.message)
        try await SearchTestSupport.waitUntil { state.translationMark(for: row) == .failed(failure.message) }
        // Tried again, the text is recognized again: none was ever made.
        state.translate()
        _ = try await startedSource(recognizer, 1)
        XCTAssertNil(translator.request(0))
    }

    func testCopiedIsSaidBesideTheColumnItWasCopiedFrom() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Open daily"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        XCTAssertTrue(state.copyText())
        XCTAssertTrue(state.isTextCopied)

        state.showTranslation()

        XCTAssertEqual(state.resultColumn, .translation)
        XCTAssertFalse(state.isTextCopied, "The image's text was copied, not its translation")
    }

    func testTryingAgainTranslatesAnImagesTextWithoutRecognizingItAgain() async throws {
        let translator = ScriptedTranslator()
        let (state, _, recognizer) = try await makeImageTranslationPanel(translator)
        state.showTranslation()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Open daily"), .finished(.completed))
        let failure = GenerationError(kind: .engineUnavailable, message: "Translation isn't available on this Mac.")
        try await startedTranslation(translator, 0).end(throwing: failure)
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(failure, asked: "zh-Hans") }

        state.translate()

        _ = try await startedTranslation(translator, 1)
        let request = try XCTUnwrap(translator.request(1))
        let text = try await request.text()
        XCTAssertEqual(text, "Open daily")
        XCTAssertNil(recognizer.source(1), "Not recognized again")
    }

    func testCopyingTheTranslationLeavesThePanelOpenAndSkipsCapture() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture) = try await makeTranslationPanel(translator)
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("季度计划周五截止。"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }

        XCTAssertTrue(state.copyText())

        XCTAssertEqual(fixture.board.string(forType: .string), "季度计划周五截止。")
        XCTAssertEqual(fixture.board.pasteboardItems?.first?.types.contains(.init(OwnWriteToken.typeIdentifier)), true)
        XCTAssertTrue(state.isTextCopied)
        // Part of it, as the translation's own Copy hands it over.
        XCTAssertTrue(state.copyText("季度"))
        XCTAssertEqual(fixture.board.string(forType: .string), "季度")
    }

    func testStoppingATranslationKeepsWhatItMadeAndSaysItIsIncomplete() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)
        state.showTranslation()
        let engine = try await startedTranslation(translator, 0)
        engine.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度计划"))
        try await SearchTestSupport.waitUntil {
            if case .translating(let snapshot, _)? = state.translationColumn { return snapshot.hasText }
            return false
        }
        XCTAssertTrue(state.canStopTranslation)

        state.stopTranslation()

        try await SearchTestSupport.waitUntil { engine.wasCancelled }
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .translation("季度计划", into: "zh-Hans", status: .stopped)
        }
        XCTAssertNil(state.translationColumnText, "Part of a translation is copied by selecting it")
        XCTAssertNil(state.translationColumnResult)
        XCTAssertEqual(state.translationColumn?.endingWords, TranslationColumnWords.stopped)

        // ⌘T tries again, as the column's Try Again does, in the region the person wants.
        state.showTranslation()
        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, Locale.Language(identifier: "zh-Hans-CN"))
    }

    func testATranslationIntoAnotherLanguageThatFailsLeavesTheOneBeforeAndSaysSo() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("季度计划"), .finished(.completed))
        let made = TranslationColumn.translation("季度计划", into: "zh-Hans", status: .complete)
        try await SearchTestSupport.waitUntil { state.translationColumn == made && state.translationColumnResult != nil }
        let failure = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Japanese on this Mac, download both languages.")

        state.translate(into: Locale.Language(identifier: "ja"))
        try await startedTranslation(translator, 1).end(throwing: failure)

        try await SearchTestSupport.waitUntil { state.translationColumn == .failedAgain(made, failure, asked: "ja") }
        XCTAssertTrue(state.isTranslationColumnJustMade)
        XCTAssertEqual(state.translationColumnText, "季度计划", "The translation from before is still the one taken")
        XCTAssertEqual(TranslationColumnWords.failedAgain(leaving: made, because: failure, asked: "ja"),
                       "Couldn't translate to Japanese. The Chinese (Simplified) translation is unchanged.")
        // ⌘T tries again, into the language that failed.
        state.showTranslation()
        _ = try await startedTranslation(translator, 2)
        XCTAssertEqual(translator.request(2)?.target, Locale.Language(identifier: "ja"))
    }

    func testATextAlreadyInTheLanguageOffersTheNextAndNothingToTranslateSaysSo() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)
        let already = GenerationError(kind: .alreadyInTargetLanguage,
                                      message: "This text is already in Chinese (Simplified).")
        state.showTranslation()
        try await startedTranslation(translator, 0).end(throwing: already)

        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(already, asked: "zh-Hans") }
        XCTAssertEqual(state.translationColumn?.language, "zh-Hans", "The column names the language it was asked")
        XCTAssertEqual(state.translationTarget(after: Locale.Language(identifier: "zh-Hans")),
                       Locale.Language(identifier: "en-US"))
        // ⌘T takes the offer of the next language, as the column's button does.
        state.showTranslation()
        try await startedTranslation(translator, 1).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .finished(.completed))
        XCTAssertTrue(translator.request(1)?.target.isSameLanguage(as: Locale.Language(identifier: "en")) == true)

        try await SearchTestSupport.waitUntil { state.translationColumn == .nothingToTranslate(into: "en") }
        XCTAssertEqual(state.translationColumn?.language, "en")
        XCTAssertEqual(state.translationColumn?.endingWords, TranslationColumnWords.nothingToTranslate)
    }

    func testTheLanguageThatFailedIsTheOneTriedAgainAfterARetryIsStopped() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)
        let missing = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from Chinese (Simplified) to English on this Mac, download both languages.")
        state.showTranslation()
        try await startedTranslation(translator, 0).end(throwing: missing)
        try await SearchTestSupport.waitUntil {
            if case .failed(_, "zh-Hans")? = state.translationColumn { return true }
            return false
        }
        state.translate(into: Locale.Language(identifier: "en"))
        try await startedTranslation(translator, 1).end(throwing: missing)
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(missing, asked: "en") }

        // Tried again and stopped before any text: the failure stays, and so does the language it was for.
        state.showTranslation()
        _ = try await startedTranslation(translator, 2)
        state.stopTranslation()
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(missing, asked: "en") }
        state.translate()
        _ = try await startedTranslation(translator, 3)
        XCTAssertEqual(translator.request(3)?.target, Locale.Language(identifier: "en-US"))
    }

    func testReturnTakesTheTranslationOnceItIsWholeAndKept() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture) = try await makeTranslationPanel(translator)
        let ref = try XCTUnwrap(state.selection.selection)
        state.showTranslation()
        let engine = try await startedTranslation(translator, 0)
        engine.send(.started(GenerationInfo(engine: "On this Mac")), .delta("季度计划"))
        try await SearchTestSupport.waitUntil { state.translationColumn?.isTranslating == true }
        XCTAssertNil(state.actionTarget, "Nothing to take while the translation is made, and not the text either")

        engine.send(.finished(.completed))

        try await SearchTestSupport.waitUntil { state.actionTarget != nil }
        let kept = try await DerivedTextStore(controller: fixture.harness.controller)
            .result(for: ref, operation: .translate)
        let saved = try XCTUnwrap(kept)
        let target = try XCTUnwrap(state.actionTarget)
        XCTAssertEqual(target.ref, ref)
        XCTAssertEqual(target.derivedText,
                       DerivedTextPaste(id: saved.id, operation: .translate, textDigest: saved.textDigest))
        XCTAssertEqual(state.actions.primaryTitle, "Copy Translation")
        XCTAssertNil(state.actions.plainTextTitle, "The translation is plain: ⇧Return takes it as Return does")

        await state.act(on: target, mode: .original, delivery: state.preferredDelivery)

        XCTAssertEqual(fixture.board.string(forType: .string), "季度计划")
        // With the column closed, Return takes the text clip again.
        state.closeResultColumn()
        XCTAssertEqual(state.actionTarget, state.copyTarget)
        XCTAssertNil(state.actionTarget?.derivedText)
    }

    func testSavingTheTranslationMakesASnippetOfItAlone() async throws {
        let translator = ScriptedTranslator()
        let (state, fixture) = try await makeTranslationPanel(translator)
        let text = try XCTUnwrap(state.selection.selectedRow)
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("季度计划周五截止。"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }

        await state.saveTextAsSnippet()

        XCTAssertEqual(state.saveMessage, "Translation saved to Snippets")
        let repository = ContentRepository(controller: fixture.harness.controller)
        let snippets = try await repository.recent(limit: 100).filter { $0.history == nil }.compactMap(\.memo)
        XCTAssertEqual(snippets.count, 1)
        let body = try await LibraryService(controller: fixture.harness.controller)
            .editingSnapshot(try XCTUnwrap(snippets.first)).body
        XCTAssertEqual(body, "季度计划周五截止。")
        // The text clip stays as it was, with no snippet of its own.
        let listed = try await repository.recent(limit: 100)
        XCTAssertNil(listed.first { $0.itemID == text.ref.itemID }?.memo)
        await state.saveTextAsSnippet()
        XCTAssertEqual(state.saveMessage, "Already in Snippets")
    }

    func testTheTranslationsActionsAreNamedForIt() {
        let notes = PasteTarget(processIdentifier: 7, bundleIdentifier: "com.apple.Notes", name: "Notes",
                                windowNumber: 1)
        let pasting = QuickAccessActions.make(target: notes, availability: .paste(notes), kind: .text, takesText: true,
                                              resultName: "Translation")
        XCTAssertEqual(pasting.primaryTitle, "Paste Translation into Notes")
        XCTAssertEqual(pasting.copyOnlyTitle, "Copy Translation")
        let copying = QuickAccessActions.make(target: nil, availability: nil, kind: .text, takesText: true,
                                              resultName: "Translation")
        XCTAssertEqual(copying.primaryTitle, "Copy Translation")
    }

    func testTheTranslationTargetIsThePersonsFirstLanguageAndTheNextOneWhereTheTextIsInIt() {
        XCTAssertEqual(TranslationTargets.first(of: ["zh-Hans-CN", "en-US"]), Locale.Language(identifier: "zh-Hans-CN"))
        XCTAssertEqual(TranslationTargets.first(of: []), Locale.Language(identifier: "en"))
        let chinese = Locale.Language(identifier: "zh-Hans")
        XCTAssertEqual(TranslationTargets.next(after: chinese, of: ["zh-Hans-CN", "ja-JP"]),
                       Locale.Language(identifier: "ja-JP"))
        XCTAssertEqual(TranslationTargets.next(after: chinese, of: ["zh-Hans-CN"]), Locale.Language(identifier: "en"))
        XCTAssertNil(TranslationTargets.next(after: Locale.Language(identifier: "en-GB"), of: ["en-US"]))
        // Once Translation's languages are known, one it doesn't offer is passed over.
        let offered = ["en-US", "en-GB", "ja-JP", "zh-Hans-CN"].map(Locale.Language.init(identifier:))
        XCTAssertEqual(TranslationTargets.first(of: ["sv-SE", "ja-JP"], offered: offered),
                       Locale.Language(identifier: "ja-JP"))
        XCTAssertEqual(TranslationTargets.next(after: Locale.Language(identifier: "ja"), of: ["sv-SE", "ja-JP"],
                                               offered: offered),
                       Locale.Language(identifier: "en-US"))
    }

    func testATranslationIntoALanguageIsMadeInTheRegionThePersonWants() {
        // Translation lists British English first.
        let offered = ["en-GB", "en-US", "pt-BR", "zh-Hans-CN"].map(Locale.Language.init(identifier:))
        let english = Locale.Language(identifier: "en")
        // British English for a person whose list names it; else the language's usual region.
        XCTAssertEqual(TranslationTargets.variant(of: english, preferred: ["zh-Hans-CN", "en-GB"], offered: offered),
                       Locale.Language(identifier: "en-GB"))
        XCTAssertEqual(TranslationTargets.variant(of: english, preferred: ["en-AU"], offered: offered),
                       Locale.Language(identifier: "en-US"))
        XCTAssertEqual(TranslationTargets.variant(of: english, preferred: [], offered: offered),
                       Locale.Language(identifier: "en-US"))
        XCTAssertEqual(TranslationTargets.first(of: ["en-GB"], offered: offered), Locale.Language(identifier: "en-GB"))
        // However the language is named, its usual region is the language's own.
        XCTAssertEqual(TranslationTargets.first(of: ["en-AU"], offered: offered), Locale.Language(identifier: "en-US"))
        XCTAssertEqual(TranslationTargets.variant(of: Locale.Language(identifier: "en-AU"), preferred: [],
                                                  offered: offered),
                       Locale.Language(identifier: "en-US"))
        // A language Translation has in one region is in that one; before anything is known, as the person names it.
        XCTAssertEqual(TranslationTargets.variant(of: Locale.Language(identifier: "pt"), preferred: ["pt-PT"],
                                                  offered: offered),
                       Locale.Language(identifier: "pt-BR"))
        XCTAssertEqual(TranslationTargets.variant(of: english, preferred: ["en-GB"], offered: []),
                       Locale.Language(identifier: "en-GB"))
        // A code names a language without its region, and only a language.
        XCTAssertEqual(TranslationTargets.code(of: "ja-JP"), "ja")
        XCTAssertEqual(TranslationTargets.code(of: "zh-Hans-CN"), "zh-Hans")
        XCTAssertNil(TranslationTargets.code(of: "zz"))
        XCTAssertNil(TranslationTargets.code(of: "123"))
        XCTAssertNil(TranslationTargets.code(of: " "))
    }

    // MARK: Downloading languages

    func testDownloadingTheLanguagesATranslationNeedsReadsTheMarksAgainAndTranslatesOnceTheyAreDownloaded() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"],
                          statuses: [("en", "zh-Hans-CN", .needsDownload), ("en", "ja-JP", .needsDownload)])
        let (state, _) = try await makeTranslationPanel(translator)
        func note(_ code: String) -> TranslationLanguageMenu.Note? {
            (state.translationLanguageMenu.preferred + state.translationLanguageMenu.others).first { $0.code == code }?
                .note
        }
        let pair = TranslationPair(source: Locale.Language(identifier: "en"),
                                   target: Locale.Language(identifier: "zh-Hans-CN"))
        let missing = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Chinese (Simplified) on this Mac, download both languages.",
                                      pair: pair)
        state.showTranslation()
        try await startedTranslation(translator, 0).end(throwing: missing)
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(missing, asked: "zh-Hans") }
        state.readTranslationLanguages()
        try await SearchTestSupport.waitUntil { note("zh-Hans") == .notDownloaded && note("ja") == .notDownloaded }

        // Download… asks the system for the pair, through the engine that translates on this Mac.
        XCTAssertEqual(state.translationColumn?.languagesToDownload, pair)
        state.downloadLanguages(pair)
        let download = try XCTUnwrap(state.languageDownload)
        XCTAssertEqual(download.pair, pair)
        XCTAssertEqual(download.configuration.source, pair.source)
        XCTAssertEqual(download.configuration.target, pair.target)
        XCTAssertNil(translator.request(1), "Nothing is translated while the system asks")
        // The person downloads English and Chinese, and answers: what each language needs is read again, and the
        // translation that needed them is made, as Try Again makes it.
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"], statuses: [("en", "ja-JP", .needsDownload)])
        state.languageDownloadEnded(download)

        XCTAssertNil(state.languageDownload)
        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, Locale.Language(identifier: "zh-Hans-CN"))
        try await SearchTestSupport.waitUntil { note("zh-Hans") == nil && note("ja") == .notDownloaded }
    }

    func testAnAnswerThatLeavesTheLanguagesNotDownloadedTranslatesNothingAndOnlyTheRequestUnderWayEnds() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN"], statuses: [("en", "zh-Hans-CN", .needsDownload)])
        let (state, _) = try await makeTranslationPanel(translator)
        let pair = TranslationPair(source: Locale.Language(identifier: "en"),
                                   target: Locale.Language(identifier: "zh-Hans-CN"))
        let missing = GenerationError(kind: .languageNotDownloaded,
                                      message: "To translate from English to Chinese (Simplified) on this Mac, download both languages.",
                                      pair: pair)
        state.showTranslation()
        try await startedTranslation(translator, 0).end(throwing: missing)
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(missing, asked: "zh-Hans") }

        // Done without downloading, or downloading still in the background: the pair needs them still.
        state.downloadLanguages(pair)
        state.languageDownloadEnded(try XCTUnwrap(state.languageDownload))
        await state.checkingDownloadedPair?.value
        XCTAssertNil(translator.request(1), "Nothing is translated before the languages are downloaded")
        XCTAssertEqual(state.translationColumn, .failed(missing, asked: "zh-Hans"))

        // Asked again for the same pair, the system asks again: the request replaces the one before, which, answered
        // after, does nothing.
        state.downloadLanguages(pair)
        let first = try XCTUnwrap(state.languageDownload)
        state.downloadLanguages(pair)
        let second = try XCTUnwrap(state.languageDownload)
        XCTAssertFalse(first === second)
        XCTAssertNotEqual(first.configuration, second.configuration, "The system is asked again for the same pair")
        XCTAssertEqual(second.pair, pair)
        translator.script(languages: ["en-US", "zh-Hans-CN"])
        let checked = state.checkingDownloadedPair
        state.languageDownloadEnded(first)
        XCTAssertTrue(state.languageDownload === second, "Only the request under way ends")
        XCTAssertTrue(state.checkingDownloadedPair == checked, "Nothing is checked for a request that was replaced")

        state.languageDownloadEnded(second)
        _ = try await startedTranslation(translator, 1)
    }

    func testAnAnswerForAnotherClipALanguageNoLongerShownOrAClosedPanelTranslatesNothing() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"],
                          statuses: [("en", "zh-Hans-CN", .needsDownload), ("en", "ja-JP", .needsDownload)])
        let (state, _) = try await makeTranslationPanel(translator)
        let chinese = TranslationPair(source: Locale.Language(identifier: "en"),
                                      target: Locale.Language(identifier: "zh-Hans-CN"))
        let japanese = TranslationPair(source: Locale.Language(identifier: "en"),
                                       target: Locale.Language(identifier: "ja-JP"))
        func missing(_ pair: TranslationPair) -> GenerationError {
            GenerationError(kind: .languageNotDownloaded,
                            message: "To translate from English to \(pair.target.displayName) on this Mac, download both languages.",
                            pair: pair)
        }
        state.showTranslation()
        try await startedTranslation(translator, 0).end(throwing: missing(chinese))
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(missing(chinese), asked: "zh-Hans") }

        // The column asked for Chinese, then failed for Japanese: the answer about Chinese isn't for what it says now.
        state.downloadLanguages(chinese)
        let forChinese = try XCTUnwrap(state.languageDownload)
        state.translate(into: Locale.Language(identifier: "ja"))
        try await startedTranslation(translator, 1).end(throwing: missing(japanese))
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(missing(japanese), asked: "ja") }
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"], statuses: [("en", "ja-JP", .needsDownload)])
        state.languageDownloadEnded(forChinese)
        await state.checkingDownloadedPair?.value
        XCTAssertNil(translator.request(2), "Nothing is translated for another language")

        // Asked for one clip, answered while the column shows another that needs the same languages: nothing is
        // translated for it.
        state.downloadLanguages(japanese)
        let forQuarterlyPlan = try XCTUnwrap(state.languageDownload)
        state.moveSelection(by: 2)
        XCTAssertEqual(state.selection.selectedRow?.title, "Notes")
        try await SearchTestSupport.waitUntil { state.translationColumn == .notStarted }
        state.translate(into: Locale.Language(identifier: "ja"))
        try await startedTranslation(translator, 2).end(throwing: missing(japanese))
        try await SearchTestSupport.waitUntil { state.translationColumn == .failed(missing(japanese), asked: "ja") }
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"])
        state.languageDownloadEnded(forQuarterlyPlan)
        await state.checkingDownloadedPair?.value
        XCTAssertNil(translator.request(3), "Nothing is translated for another clip")

        // Closed while the system asks: the request stays for the sheet, and its answer reads and translates nothing.
        state.downloadLanguages(japanese)
        let closed = try XCTUnwrap(state.languageDownload)
        state.close()
        XCTAssertTrue(state.languageDownload === closed, "The system's sheet may outlive the panel")
        state.languageDownloadEnded(closed)
        XCTAssertNil(state.languageDownload)
        XCTAssertNil(state.checkingDownloadedPair, "A closed panel reads its marks again as it opens")
        XCTAssertNil(translator.request(3))
    }

    // MARK: Translation languages

    func testTheLanguageMenuReadsWhatTranslatingNeedsAgainEachTimeThePanelOpens() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"], statuses: [("en", "ja-JP", .needsDownload)])
        let (state, _) = try await makeTranslationPanel(translator)
        func japanese() -> TranslationLanguageMenu.Note? {
            state.translationLanguageMenu.others.first { $0.code == "ja" }?.note
        }
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.preview != nil }
        state.readTranslationLanguages()
        try await SearchTestSupport.waitUntil { japanese() == .notDownloaded }

        // Changed while the panel was closed: opened again, it reads what translating needs again.
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"], statuses: [("en", "ja-JP", .unsupported)])
        state.close()
        state.open()
        try await settled(state)
        state.showTranslation()
        try await SearchTestSupport.waitUntil { state.preview != nil }
        state.readTranslationLanguages()

        try await SearchTestSupport.waitUntil { japanese() == .notAvailable }
    }

    func testTheLanguageMenuListsThePersonsLanguagesFirstAndSaysWhatEachNeedsFromTheText() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP", "fr-FR", "de-DE", "en-GB"],
                          statuses: [("en", "ja-JP", .needsDownload), ("en", "fr-FR", .unsupported)])
        let (state, _) = try await makeTranslationPanel(translator)
        // Translation's languages are read as the panel opens; nothing is said of what they need before the text shows.
        try await SearchTestSupport.waitUntil { state.knownTranslationLanguages.count == 6 }
        XCTAssertEqual(state.translationLanguageMenu.preferred.map(\.code), ["zh-Hans", "en"])
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.code), ["fr", "de", "ja"], "English once, by name")
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.note), [nil, nil, nil])

        state.showTranslation()

        try await SearchTestSupport.waitUntil { state.translationLanguageMenu.others.contains { $0.note != nil } }
        XCTAssertEqual(state.translationLanguageMenu.preferred, [
            TranslationLanguageMenu.Item(code: "zh-Hans", name: "Chinese (Simplified)", note: nil, isChosen: true),
            TranslationLanguageMenu.Item(code: "en", name: "English", note: nil, isChosen: false),
        ])
        // The others by name, each marked for what translating the text's English into it needs.
        XCTAssertEqual(state.translationLanguageMenu.others, [
            TranslationLanguageMenu.Item(code: "fr", name: "French", note: .notAvailable, isChosen: false),
            TranslationLanguageMenu.Item(code: "de", name: "German", note: nil, isChosen: false),
            TranslationLanguageMenu.Item(code: "ja", name: "Japanese", note: .notDownloaded, isChosen: false),
        ])
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.spokenName),
                       ["French, not available on this Mac", "German", "Japanese, not downloaded"])
        // The language the column shows is the one checked, though the column's own offer of a language leaves the
        // one translations are made in as it was.
        state.translate(into: Locale.Language(identifier: "de"))
        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(state.translationLanguageMenu.preferred.map(\.isChosen), [false, false])
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.isChosen), [false, true, false])
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "zh-Hans-CN"))
        // A clip whose language isn't told yet is marked for nothing, never for another clip's language.
        state.moveSelection(by: 1)
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.note), [nil, nil, nil])
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.code), ["fr", "de", "ja"])
    }

    func testALanguageThePersonPrefersIsListedFirstOnlyWhereItCanBeTranslatedInto() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "ja-JP", "fr-FR"])
        let (fixture, _) = try await makeTextFixture(translator: translator)
        try await insert("Quarterly plan", body: "The quarterly plan is due on Friday.", at: 0, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["sv-SE", "ja-JP"] })
        state.open()
        try await settled(state)

        try await SearchTestSupport.waitUntil { !state.knownTranslationLanguages.isEmpty }

        // Swedish can't be translated into; Japanese leads, then English, then the rest, and translations are made in
        // Japanese.
        XCTAssertEqual(state.translationLanguageMenu.preferred.map(\.code), ["ja", "en"])
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.code), ["fr"])
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "ja-JP"))
        XCTAssertEqual(state.translationLanguageMenu.preferred.map(\.isChosen), [true, false])
        // So is a language chosen before that Translation no longer offers.
        state.restoreTranslationTarget("sv", fixed: nil)
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "ja-JP"))
    }

    func testATranslationIntoEnglishIsInTheEnglishThePersonUses() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "en-GB", "zh-Hans-CN"],
                          statuses: [("zh-Hans", "en-GB", .needsDownload)])
        let (fixture, _) = try await makeTextFixture(translator: translator)
        try await insert("Plan", body: "季度计划已经准备好了，团队将在星期四开会讨论预算和下一步的计划。", at: 0, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["en-GB", "zh-Hans-CN"] })
        state.open()
        try await settled(state)
        try await SearchTestSupport.waitUntil { state.knownTranslationLanguages.count == 3 }

        state.showTranslation()

        _ = try await startedTranslation(translator, 0)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "en-GB"),
                       "British English, which is downloaded apart from US English")
        // English is listed once, marked for what British English needs.
        try await SearchTestSupport.waitUntil { state.translationLanguageMenu.preferred.contains { $0.note != nil } }
        XCTAssertEqual(state.translationLanguageMenu.preferred, [
            TranslationLanguageMenu.Item(code: "en", name: "English", note: .notDownloaded, isChosen: true),
            TranslationLanguageMenu.Item(code: "zh-Hans", name: "Chinese (Simplified)", note: nil, isChosen: false),
        ])
        XCTAssertEqual(state.translationLanguageMenu.others, [])
        // It fails for want of British English, and trying again asks for British English again, as does the column's
        // offer of English.
        let missing = GenerationError(kind: .languageNotDownloaded,
                                      message: "Download Chinese (Simplified) and English to translate between them.")
        try await startedTranslation(translator, 0).end(throwing: missing)
        try await SearchTestSupport.waitUntil {
            if case .failed? = state.translationColumn { return true }
            return false
        }
        state.translate()
        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, Locale.Language(identifier: "en-GB"), "Trying again")
        state.translate(into: Locale.Language(identifier: "en"))
        _ = try await startedTranslation(translator, 2)
        XCTAssertEqual(translator.request(2)?.target, Locale.Language(identifier: "en-GB"))
        // Chosen from the menu, English is British English too.
        state.chooseTranslationLanguage("zh-Hans")
        _ = try await startedTranslation(translator, 3)
        state.chooseTranslationLanguage("en")
        _ = try await startedTranslation(translator, 4)
        XCTAssertEqual(translator.request(4)?.target, Locale.Language(identifier: "en-GB"))
    }

    func testEnglishInARegionTranslationLacksIsInEnglishsUsualRegionEverywhere() async throws {
        let translator = ScriptedTranslator()
        // Translation lists British English first.
        translator.script(languages: ["en-GB", "en-US", "zh-Hans-CN"],
                          statuses: [("zh-Hans", "en-US", .needsDownload)])
        let (fixture, _) = try await makeTextFixture(translator: translator)
        try await insert("Plan", body: "季度计划已经准备好了，团队将在星期四开会讨论预算和下一步的计划。", at: 0, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["en-AU", "zh-Hans-CN"] })
        state.open()
        try await settled(state)
        try await SearchTestSupport.waitUntil { state.knownTranslationLanguages.count == 3 }

        state.showTranslation()

        // Translation has no Australian English: translations are in US English, and so are the menu's marks and a
        // choice of English.
        _ = try await startedTranslation(translator, 0)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "en-US"))
        try await SearchTestSupport.waitUntil { state.translationLanguageMenu.preferred.first?.note != nil }
        XCTAssertEqual(state.translationLanguageMenu.preferred.first?.code, "en")
        XCTAssertEqual(state.translationLanguageMenu.preferred.first?.note, .notDownloaded, "US English's")
        state.restoreTranslationTarget("en", fixed: nil)
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "en-US"))
    }

    func testAnImagesLanguageIsToldFromItsTextOnceThatIsKnown() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR", "de-DE"],
                          statuses: [("fr", "de-DE", .needsDownload), ("de", "fr-FR", .unsupported)])
        let (fixture, recognizer) = try await makeTextFixture(translator: translator)
        try await insert("Poster", types: [("public.png", try png(width: 40, height: 30))], at: 0, into: fixture)
        try await insert("Sign", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services }, preferredLanguages: { ["zh-Hans-CN", "en-US"] })
        state.open()
        try await settled(state)
        try await SearchTestSupport.waitUntil { state.knownTranslationLanguages.count == 4 }
        func note(_ code: String) -> TranslationLanguageMenu.Note? {
            let menu = state.translationLanguageMenu
            return (menu.preferred + menu.others).first { $0.code == code }?.note
        }
        // The newest image's text is recognized now, in German; nothing is said of it until it is.
        XCTAssertEqual(state.selection.selectedRow?.title, "Sign")
        state.showTextInImage()
        let recognition = try await startedSource(recognizer, 0)
        XCTAssertNil(note("fr"))
        recognition.send(.started(GenerationInfo(engine: "On this Mac")),
                         .delta("Das Museum ist täglich von neun bis achtzehn Uhr geöffnet, außer am Montag."),
                         .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        // The panel asks again as it updates.
        state.readTranslationLanguages()
        try await SearchTestSupport.waitUntil { note("fr") != nil }
        XCTAssertEqual(note("fr"), .notAvailable)
        XCTAssertNil(note("de"), "Nothing is said of the text's own language")
        // The other image's text was kept from before, in French: it is read with its preview.
        let poster = try XCTUnwrap(state.selection.rows.first { $0.title == "Poster" })
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"), texts: [
                .main: "Le rapport trimestriel est prêt, et l'équipe se réunira jeudi pour en discuter.",
            ]),
            for: DerivedTextRequest(source: poster.ref, operation: .extractText, keepsLineBreaks: true))
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Poster")
        try await SearchTestSupport.waitUntil { note("de") != nil }
        XCTAssertEqual(note("de"), .notDownloaded)
    }

    func testChoosingALanguageTranslatesIntoItAndEveryTranslationFromThen() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "ja-JP"])
        let (state, _) = try await makeTranslationPanel(translator)
        try await SearchTestSupport.waitUntil { !state.knownTranslationLanguages.isEmpty }
        state.showTranslation()
        try await startedTranslation(translator, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                         .delta("季度计划周五截止。"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.translationColumnResult != nil }

        XCTAssertEqual(state.chooseTranslationLanguage("ja"), "ja", "The choice, for the panel to keep")

        let japanese = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, Locale.Language(identifier: "ja-JP"), "As Translation has it")
        XCTAssertEqual(state.translationLanguageMenu.preferred.map(\.isChosen), [false, false])
        XCTAssertEqual(state.translationLanguageMenu.others.map(\.isChosen), [true], "The language translated into")
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "ja-JP"))
        // Choosing it again while it is made translates nothing more.
        state.chooseTranslationLanguage("ja")
        japanese.send(.started(GenerationInfo(engine: "On this Mac")), .delta("四半期計画"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.translationColumn == .translation("四半期計画", into: "ja", status: .complete)
        }
        state.chooseTranslationLanguage("ja")
        // The next clip's translation is made in it, and an image's text is recognized first, as for ⌘T.
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.kind, .image)
        state.showTranslation()
        try await SearchTestSupport.waitUntil {
            if case .recognizingText(into: "ja", _)? = state.translationColumn { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(translator.request(2), "Nothing more was translated")
    }

    func testChoosingALanguageForAClipWithoutItsColumnShowsTheColumnTranslatingIntoIt() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)
        XCTAssertFalse(state.isPreviewExpanded)

        state.chooseTranslationLanguage("fr")

        XCTAssertTrue(state.isPreviewExpanded)
        XCTAssertEqual(state.resultColumn, .translation)
        _ = try await startedTranslation(translator, 0)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "fr"))
        // For an image, its text is recognized first, then translated into the language chosen.
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.kind, .image)
        state.chooseTranslationLanguage("de")
        try await SearchTestSupport.waitUntil {
            if case .recognizingText(into: "de", _)? = state.translationColumn { return true }
            return false
        }
        XCTAssertNil(translator.request(1), "Not before the image's text is known")
    }

    func testTheLanguageChosenBeforeIsTheOneTranslationsAreMadeIn() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)

        state.restoreTranslationTarget("fr", fixed: nil)
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "fr"))
        state.showTranslation()
        _ = try await startedTranslation(translator, 0)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "fr"))
        // Without a choice, or with one that names no language, the first the person prefers.
        state.restoreTranslationTarget(nil, fixed: nil)
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "zh-Hans-CN"))
        for nothing in ["", "zz", "123"] {
            state.restoreTranslationTarget(nothing, fixed: nil)
            XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "zh-Hans-CN"), nothing)
        }
        // A choice is kept as translations name the language, and one that names none chooses nothing.
        XCTAssertEqual(state.chooseTranslationLanguage("ja-JP"), "ja")
        XCTAssertNil(state.chooseTranslationLanguage("zz"))
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "ja"))
    }

    func testALanguageFixedInSettingsIsTheOneTranslationsAreMadeInAndTheMenuTranslatesIntoAnotherOnce() async throws {
        let translator = ScriptedTranslator()
        let (state, _) = try await makeTranslationPanel(translator)

        state.restoreTranslationTarget("fr", fixed: "ja")
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "ja"), "The fixed language, not the last used")
        state.showTranslation()
        _ = try await startedTranslation(translator, 0)
        XCTAssertEqual(translator.request(0)?.target, Locale.Language(identifier: "ja"))
        // A language chosen in the menu translates the clip into it and is kept as the last used one, but the fixed
        // language stays the one translations are made in.
        XCTAssertEqual(state.chooseTranslationLanguage("de"), "de")
        _ = try await startedTranslation(translator, 1)
        XCTAssertEqual(translator.request(1)?.target, Locale.Language(identifier: "de"))
        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "ja"))
        // Without a fixed language, or with one that names none, the last used one again.
        for nothing in [nil, "", "zz"] as [String?] {
            state.restoreTranslationTarget("de", fixed: nothing)
            XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "de"), String(describing: nothing))
        }
    }

    func testALanguageFixedInSettingsThatTranslationDoesntOfferGivesWayToTheLastUsedOne() async throws {
        let translator = ScriptedTranslator()
        translator.script(languages: ["en-US", "zh-Hans-CN", "fr-FR", "ja-JP"])
        let (state, _) = try await makeTranslationPanel(translator)
        try await SearchTestSupport.waitUntil { state.knownTranslationLanguages.count == 4 }

        state.restoreTranslationTarget("fr", fixed: "sv")

        XCTAssertEqual(state.translationTarget, Locale.Language(identifier: "fr-FR"))
        // Nor is a code that names no language taken, whatever Translation offers.
        XCTAssertEqual(TranslationTargets.target(fixed: "zz", lastUsed: nil, preferred: ["zh-Hans-CN"], offered: []),
                       Locale.Language(identifier: "zh-Hans-CN"))
        // The language menu checks the fixed language for a clip whose column shows none.
        state.restoreTranslationTarget("fr", fixed: "ja")
        XCTAssertEqual(state.translationLanguageMenu.others.filter(\.isChosen).map(\.code), ["ja"])
        XCTAssertEqual(state.translationLanguageMenu.preferred.filter(\.isChosen).map(\.code), [])
    }

    func testFindingNoTextInTheOtherLayoutReplacesTheTextMadeBefore() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.selectedRow)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Line one\nline two"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        state.toggleKeepLineBreaks()

        try await startedSource(recognizer, 1).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .finished(.completed))

        try await SearchTestSupport.waitUntil { state.textColumn == .noText }
        XCTAssertNil(state.textColumnText)
        XCTAssertNil(state.textColumnResult)
        XCTAssertNil(state.textMark(for: row))
        let store = DerivedTextStore(controller: fixture.harness.controller)
        try await SearchTestSupport.waitUntil {
            try await store.result(for: row.ref, operation: .extractText)?.text == ""
        }
    }

    func testTheTextAskedForIsRecognizedOnceWhereverTheSelectionGoes() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Notes", at: 1, into: fixture)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let screenshot = try XCTUnwrap(state.selection.selection)

        // Asked for, then left at once, before what was kept of it has been read.
        state.showTextInImage()
        state.moveSelection(by: 1)

        _ = try await startedSource(recognizer, 0)
        state.moveSelection(by: -1)
        XCTAssertEqual(state.textColumnRef, screenshot)
        try await SearchTestSupport.waitUntil { state.textColumn?.isRecognizing == true }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts.count, 1, "Coming back starts nothing more")
    }

    func testAskingAgainAfterAFailureTriesAgain() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        state.showTextInImage()
        let engine = try await startedSource(recognizer, 0)
        engine.send(.started(GenerationInfo(engine: "On this Mac")))
        engine.end(throwing: failure)
        try await SearchTestSupport.waitUntil { state.textColumn == .failed(failure) }

        state.showTextInImage()

        _ = try await startedSource(recognizer, 1)
    }

    func testTryingAgainWaitsAsLongAsTheProviderAskedAndOnlyForIt() async throws {
        let clock = TestClock(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let cloud = SendingImageTranslator()
        let (state, _) = try await makeCloudPanel(answered: true, now: { clock.now }) {
            .success($0 == .translate ? cloud : nil)
        }
        state.showTranslation()
        XCTAssertNil(state.tooSoonToTranslate(into: nil), "Nothing has failed")
        try await startedTranslation(cloud.text, 0).end(throwing: ProviderStream.rateLimited(retryAfter: .seconds(20),
                                                                                              by: .anthropic))
        try await SearchTestSupport.waitUntil { state.translationColumn?.isFailed == true }

        XCTAssertEqual(state.tooSoonToTranslate(into: nil), .seconds(20))
        XCTAssertEqual(state.tooSoonToTryAgain(.translate), .seconds(20))
        XCTAssertNil(state.tooSoonToTryAgain(.extractText), "Only the task that failed waits")
        // With the provider that asked to wait, it waits; with this Mac, or another provider, it goes.
        XCTAssertEqual(state.tooSoon(.translate, choosing: .cloud(.anthropic)), .seconds(20))
        XCTAssertNil(state.tooSoon(.translate, choosing: .onThisMac))
        XCTAssertNil(state.tooSoon(.translate, choosing: .cloud(.openAI)))
        state.closeResultColumn()
        XCTAssertEqual(state.tooSoonToTranslate(into: nil), .seconds(20), "Whether or not the column shows it")
        clock.now += 19.5
        XCTAssertEqual(state.tooSoonToTranslate(into: nil), .seconds(1))
        clock.now += 0.5
        XCTAssertNil(state.tooSoonToTranslate(into: nil), "Once it may help, Try Again tries again")
    }

    func testClearingSavedResultsReadsTheColumnAgain() async throws {
        let (fixture, _) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let image = try XCTUnwrap(state.selection.selectedRow?.ref)
        let store = DerivedTextStore(controller: fixture.harness.controller)
        _ = try await store.save(GenerationSnapshot(phase: .finished(.completed),
                                                    info: GenerationInfo(engine: "On this Mac", model: "test"),
                                                    texts: [.main: "Kept notes"]),
                                 for: DerivedTextRequest(source: image, operation: .extractText, keepsLineBreaks: true))
        state.showTextInImage()
        try await SearchTestSupport.waitUntil {
            if case .text("Kept notes", _, _)? = state.textColumn { true } else { false }
        }
        _ = try await store.removeAll()
        fixture.services.derivedText?.forgetSavedResults()

        state.savedResultsCleared()

        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }
    }

    func testARecognitionWaitingOnTheStoreCanBeStopped() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let busy = try await occupyWriter(of: fixture.harness.controller)
        state.showTextInImage()
        XCTAssertEqual(state.textColumn, .loading)
        XCTAssertTrue(state.canStopTextRecognition, "⌘. stops it before it starts")

        state.stopTextRecognition()

        try await busy.value
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [])
        XCTAssertFalse(state.canStopTextRecognition)
    }

    func testTurningKeepLineBreaksOverBeforeTheRecognitionStartsChangesItsLayout() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let busy = try await occupyWriter(of: fixture.harness.controller)
        state.showTextInImage()
        XCTAssertEqual(state.textColumn, .loading)

        XCTAssertFalse(state.toggleKeepLineBreaks())

        try await busy.value
        _ = try await startedSource(recognizer, 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recognizer.layouts, [false])
    }

    func testReturnTakesTheTextBesideAnImageOnceItIsKept() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let ref = try XCTUnwrap(state.selection.selection)
        state.showTextInImage()
        let engine = try await startedSource(recognizer, 0)
        engine.send(.started(GenerationInfo(engine: "On this Mac")))
        try await SearchTestSupport.waitUntil { state.textColumn?.isRecognizing == true }
        XCTAssertNil(state.actionTarget, "Nothing to take while the text is made, and not the image either")

        engine.send(.delta("Quarterly plan"), .finished(.completed))

        try await SearchTestSupport.waitUntil { state.actionTarget != nil }
        let saved = try await DerivedTextStore(controller: fixture.harness.controller)
            .result(for: ref, operation: .extractText)
        let target = try XCTUnwrap(state.actionTarget)
        XCTAssertEqual(target.ref, ref)
        XCTAssertEqual(target.derivedText,
                       DerivedTextPaste(id: try XCTUnwrap(saved).id, operation: .extractText,
                                        textDigest: try XCTUnwrap(saved).textDigest))
        XCTAssertEqual(state.actions.primaryTitle, "Copy Text")
        XCTAssertNil(state.actions.plainTextTitle, "The text is plain: ⇧Return takes it as Return does")

        await state.act(on: target, mode: .original, delivery: state.preferredDelivery)

        XCTAssertEqual(fixture.board.string(forType: .string), "Quarterly plan")
        // ⇧Return takes the text the same way.
        await state.act(on: target, mode: .plainText, delivery: state.preferredDelivery)
        XCTAssertEqual(fixture.board.string(forType: .string), "Quarterly plan")
        // With the column closed, Return takes the clip again.
        state.closeResultColumn()
        XCTAssertEqual(state.actionTarget, state.copyTarget)
        XCTAssertNil(state.actionTarget?.derivedText)
        XCTAssertEqual(state.actionTarget?.ref, ref)
    }

    func testReturnTakesNothingUntilTheTextIsWholeAndKept() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")

        // While what was kept of it is read.
        let reading = try await occupyWriter(of: fixture.harness.controller)
        state.showTextInImage()
        XCTAssertEqual(state.textColumn, .loading)
        XCTAssertNil(state.actionTarget)
        try await reading.value

        // Failed.
        let failing = try await startedSource(recognizer, 0)
        failing.send(.started(GenerationInfo(engine: "On this Mac")))
        failing.end(throwing: failure)
        try await SearchTestSupport.waitUntil { state.textColumn == .failed(failure) }
        XCTAssertNil(state.actionTarget)

        // No text.
        state.extractText()
        try await startedSource(recognizer, 1).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumn == .noText }
        XCTAssertNil(state.actionTarget)

        // Made, while it is being kept.
        let saving = try await occupyWriter(of: fixture.harness.controller)
        state.extractText()
        try await startedSource(recognizer, 2).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Quarterly plan"), .finished(.completed))
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Quarterly plan", keepsLineBreaks: true, status: .complete)
        }
        XCTAssertNil(state.actionTarget, "Not kept yet")
        try await saving.value
        try await SearchTestSupport.waitUntil { state.actionTarget?.derivedText != nil }

        // Made, and the library couldn't keep it: it shows and copies, but Return takes nothing.
        state.extractText()
        let unkept = try await startedSource(recognizer, 3)
        try await fixture.harness.controller.close()
        unkept.send(.started(GenerationInfo(engine: "On this Mac")), .delta("Kept nowhere"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumn == .unsaved("Kept nowhere", keepsLineBreaks: true) }
        XCTAssertNil(state.actionTarget)
        XCTAssertEqual(state.textColumnText, "Kept nowhere")
    }

    func testPartOfATextIsNeitherTakenNorCopiedWholeNorSaved() async throws {
        let (fixture, _) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let ref = try XCTUnwrap(state.selection.selection)
        // Kept from before as part of a text: stopped before it was whole.
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .stopped(.person), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Part of a"]),
            for: DerivedTextRequest(source: ref, operation: .extractText, keepsLineBreaks: true))
        state.showTextInImage()
        try await SearchTestSupport.waitUntil {
            state.textColumn == .text("Part of a", keepsLineBreaks: true, status: .stopped)
        }

        XCTAssertNil(state.actionTarget)
        XCTAssertNil(state.textColumnText)
        XCTAssertFalse(state.copyText())
        XCTAssertTrue(state.copyText("Part"), "What is selected of it can be copied")
        let outcome = await state.saveTextAsSnippet()
        XCTAssertEqual(outcome, .nothingToSave)
    }

    func testCopyingTheTextBesideAnImageLeavesThePanelOpenAndSaysSo() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Notes", at: 1, into: fixture)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        var completed = false
        state.onCompleted = { _ in completed = true }
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Quarterly plan\nQ3"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        XCTAssertFalse(state.isTextCopied)

        XCTAssertTrue(state.copyText())

        XCTAssertEqual(fixture.board.string(forType: .string), "Quarterly plan\nQ3")
        // Marked as Keeptide's own: capture skips it.
        XCTAssertEqual(fixture.board.pasteboardItems?.first?.types.contains(.init(OwnWriteToken.typeIdentifier)), true)
        XCTAssertTrue(state.isTextCopied)
        // Part of it, as the text's own Copy hands it over.
        XCTAssertTrue(state.copyText("Q3"))
        XCTAssertEqual(fixture.board.string(forType: .string), "Q3")
        XCTAssertFalse(completed, "Copying the text is no action on the clip: the panel stays")
        // What it says belongs to the image it copied: another clip has nothing copied.
        state.moveSelection(by: 1)
        XCTAssertFalse(state.isTextCopied)
    }

    func testWhatASaveOfTheTextCameToIsNotSaidOverAnotherClip() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Notes", at: 1, into: fixture)
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Quarterly plan"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }
        let busy = try await occupyWriter(of: fixture.harness.controller)

        let saving = Task { await state.saveTextAsSnippet() }
        try await Task.sleep(for: .milliseconds(100))
        state.moveSelection(by: 1)
        try await busy.value
        let outcome = await saving.value

        XCTAssertEqual(state.selection.selectedRow?.title, "Notes")
        XCTAssertNil(state.saveMessage)
        // Under way as the selection moved, the save was asked for and says nothing over the other clip; it stopped
        // while waiting for the store, before it made anything, as a clip's save does.
        XCTAssertEqual(outcome, .interrupted)
        let repository = ContentRepository(controller: fixture.harness.controller)
        let saved = try await repository.recent(limit: 100).filter { $0.history == nil }
        XCTAssertEqual(saved.count, 0)
        // Back on the image, it saves, and then knows it saved.
        state.moveSelection(by: -1)
        state.showTextInImage()
        try await SearchTestSupport.waitUntil { state.textColumnText == "Quarterly plan" }
        let first = await state.saveTextAsSnippet()
        XCTAssertEqual(first, .said("Text saved to Snippets"))
        let again = await state.saveTextAsSnippet()
        XCTAssertEqual(again, .said("Already in Snippets"))
        let savedAgain = try await repository.recent(limit: 100).filter { $0.history == nil }
        XCTAssertEqual(savedAgain.count, 1)
    }

    func testSavingTheTextBesideAnImageMakesASnippetOfItAlone() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        let image = try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1,
                                     into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTextInImage()
        try await startedSource(recognizer, 0).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .delta("Quarterly plan"), .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumnResult != nil }

        await state.saveTextAsSnippet()

        XCTAssertEqual(state.saveMessage, "Text saved to Snippets")
        let repository = ContentRepository(controller: fixture.harness.controller)
        let snippets = try await repository.recent(limit: 100).filter { $0.history == nil }.compactMap(\.memo)
        XCTAssertEqual(snippets.count, 1)
        let body = try await LibraryService(controller: fixture.harness.controller)
            .editingSnapshot(try XCTUnwrap(snippets.first)).body
        XCTAssertEqual(body, "Quarterly plan")
        // The image stays as it was, with no snippet of its own.
        let listed = try await repository.recent(limit: 100)
        XCTAssertNil(listed.first { $0.itemID == image.id }?.memo)

        // Saved again in this showing, it is there already.
        await state.saveTextAsSnippet()
        XCTAssertEqual(state.saveMessage, "Already in Snippets")
        let again = try await repository.recent(limit: 100).filter { $0.history == nil }
        XCTAssertEqual(again.count, 1)
    }

    func testEachImageCardSaysWhatIsKnownOfItsText() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Notes", at: 1, into: fixture)
        let kept = try await insert("Kept", types: [("public.png", try png(width: 40, height: 30))], at: 2,
                                    into: fixture)
        try await insert("Older", types: [("public.png", try png(width: 30, height: 40))], at: 3, into: fixture)
        try await insert("Newer", types: [("public.png", try png(width: 20, height: 20))], at: 4, into: fixture)
        try await insert("Cut off", types: [("public.png", try png(width: 50, height: 30))], at: 0, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let rows = state.selection.rows
        let keptRef = try XCTUnwrap(rows.first { $0.title == "Kept" }?.ref)
        XCTAssertEqual(keptRef.itemID, kept.id)
        let store = DerivedTextStore(controller: fixture.harness.controller)
        _ = try await store.save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Kept from before"]),
            for: DerivedTextRequest(source: keptRef, operation: .extractText, keepsLineBreaks: true))
        _ = try await store.save(
            GenerationSnapshot(phase: .finished(.truncated), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Cut off at the length limit"]),
            for: DerivedTextRequest(source: try XCTUnwrap(rows.first { $0.title == "Cut off" }?.ref),
                                    operation: .extractText, keepsLineBreaks: true))
        func mark(_ title: String) -> StripTextMark? {
            rows.first { $0.title == title }.flatMap { state.textMark(for: $0) }
        }

        // What was kept from before is read with the cards' details.
        state.loadDetails(for: rows.map(\.ref), frameSize: CGSize(width: 200, height: 200))
        try await SearchTestSupport.waitUntil { mark("Kept") == .hasText }
        XCTAssertEqual(mark("Cut off"), .hasText, "Text cut off at its length limit is text, as when it is made now")
        XCTAssertNil(mark("Notes"), "Only an image has text in it")
        XCTAssertNil(mark("Newer"))
        XCTAssertNil(mark("Older"))

        // The newest recognized, and the older one waiting its turn behind it.
        state.showTextInImage()
        let newer = try await startedSource(recognizer, 0)
        newer.send(.started(GenerationInfo(engine: "On this Mac")))
        try await SearchTestSupport.waitUntil { mark("Newer") == .recognizing }
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selection.selectedRow?.title, "Older")
        state.showTextInImage()
        try await SearchTestSupport.waitUntil { mark("Older") == .waiting }

        newer.send(.delta("Newer text"), .finished(.completed))
        try await SearchTestSupport.waitUntil { mark("Newer") == .hasText }
        let failure = GenerationError(kind: .engineUnavailable, message: "Text couldn't be recognized in this image.")
        let older = try await startedSource(recognizer, 1)
        older.send(.started(GenerationInfo(engine: "On this Mac")))
        older.end(throwing: failure)
        try await SearchTestSupport.waitUntil { mark("Older") == .failed(failure.message) }

        // Recognized again and stopped: the mark it had before.
        state.extractText()
        _ = try await startedSource(recognizer, 2)
        try await SearchTestSupport.waitUntil { mark("Older") == .recognizing }
        state.stopTextRecognition()
        try await SearchTestSupport.waitUntil { mark("Older") == .failed(failure.message) }

        // No text found: no mark.
        state.extractText()
        try await startedSource(recognizer, 3).send(.started(GenerationInfo(engine: "On this Mac")),
                                                    .finished(.completed))
        try await SearchTestSupport.waitUntil { state.textColumn == .noText }
        XCTAssertNil(mark("Older"))

        // Recognized again and failed where text was kept from before: the card still says it has text, and opened
        // again, it says nothing of the failure before the store has said what it keeps.
        state.select(try XCTUnwrap(rows.first { $0.title == "Kept" }?.id))
        state.extractText()
        try await startedSource(recognizer, 4).end(throwing: failure)
        try await SearchTestSupport.waitUntil {
            if case .failedAgain? = state.textColumn { return true }
            return false
        }
        XCTAssertEqual(mark("Kept"), .hasText)
        state.close()
        state.open()
        try await settled(state)
        XCTAssertNil(mark("Kept"), "Not failed: text kept from before may stand")
        state.loadDetails(for: rows.map(\.ref), frameSize: CGSize(width: 200, height: 200))
        try await SearchTestSupport.waitUntil { mark("Kept") == .hasText }
    }

    func testWhatWasKeptIsReadAgainForEachShowingAndALateReadStaysInItsOwn() async throws {
        let (fixture, _) = try await makeTextFixture()
        try await insert("Kept", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.rows.first)
        _ = try await DerivedTextStore(controller: fixture.harness.controller).save(
            GenerationSnapshot(phase: .finished(.completed), info: GenerationInfo(engine: "On this Mac"),
                               texts: [.main: "Kept from before"]),
            for: DerivedTextRequest(source: row.ref, operation: .extractText, keepsLineBreaks: true))

        // Asked in one showing, the answer comes after the panel closed and opened again: it is not this showing's.
        let busy = try await occupyWriter(of: fixture.harness.controller)
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 200, height: 200))
        state.close()
        state.open()
        try await settled(state)
        try await busy.value
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(state.textMark(for: try XCTUnwrap(state.selection.rows.first)))

        // This showing asks for itself.
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 200, height: 200))
        try await SearchTestSupport.waitUntil { state.textMark(for: row) == .hasText }
    }

    func testTheColumnSaysWhatItIsDoingAndHowMuchItFound() {
        let queued = GenerationSnapshot(phase: .queued, info: nil)
        let running = GenerationSnapshot(phase: .waiting, info: GenerationInfo(engine: "On this Mac"))
        XCTAssertEqual(TextColumnWords.subtitle(for: .recognizing(queued), engine: .onThisMac),
                       "Waiting to recognize on this Mac…")
        XCTAssertEqual(TextColumnWords.subtitle(for: .recognizing(running), engine: .onThisMac),
                       "Recognizing on this Mac…")
        XCTAssertEqual(TextColumnWords.subtitle(for: .text("One\nTwo\n\nThree", keepsLineBreaks: true,
                                                           status: .complete), engine: .onThisMac),
                       "Recognized on this Mac, 3 lines")
        XCTAssertEqual(TextColumnWords.subtitle(for: .text("One two\n\nThree", keepsLineBreaks: false,
                                                           status: .complete), engine: .onThisMac),
                       "Recognized on this Mac, 2 paragraphs")
        XCTAssertEqual(TextColumnWords.subtitle(for: .unsaved("One", keepsLineBreaks: false), engine: .onThisMac),
                       "Recognized on this Mac, 1 paragraph")
        XCTAssertEqual(TextColumnWords.subtitle(for: .text("One", keepsLineBreaks: true, status: .complete),
                                                engine: .cloud("Claude Haiku 5.5")),
                       "Recognized with Claude Haiku 5.5, 1 line")
        XCTAssertEqual(TextColumnWords.recognizing(pixelSize: CGSize(width: 2880, height: 1800)),
                       "Recognizing text in a \(2880.formatted()) × \(1800.formatted()) image…")
        for size in [CGSize(width: CGFloat.nan, height: 10), CGSize(width: CGFloat.infinity, height: 10),
                     CGSize(width: 1e30, height: 10)] {
            XCTAssertEqual(TextColumnWords.recognizing(pixelSize: size), "Recognizing text in the image…")
        }
    }

    func testStoppingTheRecognitionLeavesNothingMade() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.showTextInImage()
        let engine = try await startedSource(recognizer, 0)
        engine.send(.started(GenerationInfo(engine: "On this Mac")))

        state.stopTextRecognition()

        try await SearchTestSupport.waitUntil { engine.wasCancelled }
        try await SearchTestSupport.waitUntil { state.textColumn == .notStarted }
    }

    func testClosingThePanelForgetsNothingAskedFor() async throws {
        let (fixture, recognizer) = try await makeTextFixture()
        try await insert("Screenshot", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        // A recognition the person asked for goes on once the panel closes, as one under way does.
        state.showTextInImage()
        state.close()

        _ = try await startedSource(recognizer, 0)
    }

    func testImagePreviewComesFromThePreviewService() async throws {
        let fixture = try makeFixture()
        try await insert("pixel", types: [("public.png", try png(width: 3000, height: 2000))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.togglePreview()
        try await SearchTestSupport.waitUntil { state.preview != nil }

        guard case .image(let image, let pixelSize)? = state.preview else {
            return XCTFail("Expected an image preview, got \(String(describing: state.preview))")
        }
        XCTAssertEqual(pixelSize, CGSize(width: 3000, height: 2000))
        // The picture is cut down to what the preview card can show, while its size stays the real one.
        XCTAssertEqual(max(image.width, image.height), 1520)
    }

    func testImagePreviewFallsBackToInfoWhenNothingDecodes() async throws {
        let fixture = try makeFixture()
        try await insert("pixel", types: [("public.png", Data([0x89, 0x50, 0x4E, 0x47]))], at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.togglePreview()
        try await SearchTestSupport.waitUntil { state.preview != nil }

        XCTAssertEqual(state.preview, .info(kind: .image, sourceApp: "test.source"))
    }

    func testOriginalImageLoadCannotOverwriteANewerSelection() async throws {
        let fixture = try makeFixture()
        try await insert("older", types: [("public.png", try png(width: 40, height: 30))], at: 1, into: fixture)
        try await insert("newer", types: [("public.png", try png(width: 80, height: 60))], at: 2, into: fixture)
        let gate = SecondReadCancellationGate()
        let repository = ContentRepository(controller: fixture.harness.controller)
        var gated = fixture.services
        gated.preview = PreviewService(read: { ref in
            try await gate.enter()
            return try await repository.read(ref)
        })
        let services = gated
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        state.togglePreview()
        try await SearchTestSupport.waitUntil {
            guard case .image(_, let size)? = state.preview else { return false }
            return size == CGSize(width: 80, height: 60)
        }

        state.loadOriginalPreview()
        try await SearchTestSupport.waitUntil { await gate.waiting == 1 }
        XCTAssertTrue(state.isLoadingOriginalPreview)
        state.moveSelection(by: 1)

        try await SearchTestSupport.waitUntil { await gate.cancelled == 1 }
        try await SearchTestSupport.waitUntil {
            guard case .image(_, let size)? = state.preview else { return false }
            return size == CGSize(width: 40, height: 30)
        }
        XCTAssertFalse(state.isLoadingOriginalPreview)
        XCTAssertNil(state.previewMessage)
    }

    func testCancelledOriginalLoadCannotClearANewerLoadForTheSameContent() async throws {
        let fixture = try makeFixture()
        try await insert("image", types: [("public.png", try png(width: 80, height: 60))], at: 1, into: fixture)
        let gate = SameReferenceOriginalReadGate()
        let repository = ContentRepository(controller: fixture.harness.controller)
        var gated = fixture.services
        gated.preview = PreviewService(read: { ref in
            let content = try await repository.read(ref)
            await gate.enter()
            return content
        })
        let services = gated
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        state.togglePreview()
        try await SearchTestSupport.waitUntil { state.preview != nil }

        state.loadOriginalPreview()
        try await SearchTestSupport.waitUntil { await gate.isWaiting(call: 2) }
        state.close()
        state.open()
        try await settled(state)
        state.togglePreview()
        try await SearchTestSupport.waitUntil { state.preview != nil }

        state.loadOriginalPreview()
        try await SearchTestSupport.waitUntil { await gate.isWaiting(call: 4) }
        XCTAssertTrue(state.isLoadingOriginalPreview)

        await gate.release(call: 2)
        try await SearchTestSupport.waitUntil { await gate.didReturn(call: 2) }
        // Let the cancelled task leave PreviewService and run its state cleanup.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(state.isLoadingOriginalPreview)
        XCTAssertNil(state.previewMessage)

        await gate.release(call: 4)
        try await SearchTestSupport.waitUntil { !state.isLoadingOriginalPreview }
        guard case .image(_, let size)? = state.preview else {
            return XCTFail("New original preview disappeared")
        }
        XCTAssertEqual(size, CGSize(width: 80, height: 60))
    }

    func testEmptyStatesUseTheStripCopy() {
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noContent, notice: nil),
                       QuickAccessStatus.Message(text: "No clips yet. Copy something and it shows up here.", detail: nil))
        XCTAssertEqual(QuickAccessStatus.empty(phase: .libraryUnavailable, notice: nil),
                       QuickAccessStatus.Message(text: "Library unavailable",
                                                 detail: "Recent clips appear here once the library opens."))

        // Each list says what is missing in its own words, and points the way.
        let prompts = QuickAccessList.collection(CollectionID())
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noContent, notice: nil, list: .snippets).text,
                       "No snippets yet. Save a clip with ⌘S.")
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noContent, notice: nil, list: .snippets, favoritesOnly: true).text,
                       "No favorites yet. Mark a snippet with ⌘D.")
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noContent, notice: nil, list: prompts, favoritesOnly: true,
                                               collectionName: "Prompts").text,
                       "No favorites in Prompts yet.")
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noContent, notice: nil, list: prompts, collectionName: "Prompts").text,
                       "Nothing in Prompts yet. Switch to All (⌘[), pick a clip and press ⇧⌘M.")
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: nil, list: .snippets),
                       QuickAccessStatus.Message(text: "No results in Snippets", detail: "Switch to All to search everything."))
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: nil, list: prompts, collectionName: "Prompts"),
                       QuickAccessStatus.Message(text: "No results in Prompts", detail: "Switch to All to search everything."))
        // Without the index a memo list beyond Snippets cannot be told, and the message says so rather than showing nothing.
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: .rebuilding, list: .snippets, favoritesOnly: true).text,
                       "Index is rebuilding — favorites are unavailable for a moment.")
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: .searchUnavailable, list: .snippets,
                                               favoritesOnly: true).text,
                       "Search is unavailable — favorites need the index.")
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: .rebuilding, list: prompts, collectionName: "Prompts").text,
                       "Index is rebuilding — this list is unavailable for a moment.")
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: .searchUnavailable, list: prompts,
                                               collectionName: "Prompts").text,
                       "Search is unavailable — this list needs the index.")
        // Snippets searched while the index rebuilds show what the index has, and say it may be incomplete.
        XCTAssertEqual(QuickAccessStatus.empty(phase: .noResults, notice: .rebuilding, list: .snippets),
                       QuickAccessStatus.Message(text: "No results in Snippets", detail: QuickAccessStatus.rebuilding))
    }

    // MARK: Lists

    func testSwitchingToSnippetsBrowsesMemoFacetsByLastUse() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-3_600)
        var clips: [ItemValue] = []
        for index in 0..<4 {
            clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        try await use(clips[0], times: 3, lastAt: clips[0].lastCopiedAt + 10, in: fixture)
        let library = LibraryService(controller: fixture.harness.controller)
        let olderMemo = try await library.saveAsMemo(clips[1].id).ref
        let newerMemo = try await library.saveAsMemo(clips[2].id).ref
        try await LocalUsageStore(controller: fixture.harness.controller).record(
            UseReceipt(ref: olderMemo, occurredAt: clips[2].lastCopiedAt + 10, outcome: .success),
            now: clips[2].lastCopiedAt + 10
        )
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 1)
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0"])

        state.setList(.snippets)
        try await settled(state)

        XCTAssertEqual(state.list, .snippets)
        XCTAssertFalse(state.showsRecentClips)
        // Memos by their last use, the used one first though it was copied earlier; no frequent wing, and nothing of
        // the clip that was never saved.
        XCTAssertEqual(state.selection.rows.map(\.ref), [olderMemo, newerMemo])
        XCTAssertEqual(state.selection.rows.map(\.facet), [.memo, .memo])
        XCTAssertEqual(state.selection.frequentCount, 0)
        XCTAssertEqual(state.selection.selectedRow?.ref, olderMemo)
        XCTAssertFalse(state.hasMoreRows)
    }

    func testFavoritesOnlyUnderAllSwitchesToSnippets() async throws {
        let fixture = try makeFixture()
        let plain = try await insert("plain snippet", at: 1, into: fixture)
        let starred = try await insert("starred snippet", at: 2, into: fixture)
        let library = LibraryService(controller: fixture.harness.controller)
        _ = try await library.saveAsMemo(plain.id)
        let starredMemo = try await library.saveAsMemo(starred.id, isFavorite: true).ref
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.toggleFavoritesOnly()
        try await settled(state)

        XCTAssertEqual(state.list, .snippets)
        XCTAssertTrue(state.favoritesOnly)
        XCTAssertTrue(state.hasFiltersOrQuery)
        XCTAssertEqual(state.selection.rows.map(\.ref), [starredMemo])
        XCTAssertEqual(state.selection.rows.first?.isFavorite, true)
    }

    func testFavoritesOnlyUnderAllSaysWhichListItShows() async throws {
        let fixture = try makeFixture()
        let starred = try await insert("starred snippet", at: 1, into: fixture)
        _ = try await LibraryService(controller: fixture.harness.controller).saveAsMemo(starred.id, isFavorite: true)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        let announced = Announcements()
        state.announce = { announced.messages.append($0) }
        state.open()
        try await settled(state)

        // The list changes from All to Snippets, so VoiceOver hears it, as after any change of list.
        state.toggleFavoritesOnly()
        try await settled(state)
        XCTAssertEqual(announced.messages, ["Snippets, 1 item"])
    }

    func testAListChangedJustBeforeClosingIsNotAnnouncedLater() async throws {
        let fixture = try makeFixture()
        try await insert("clip", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let announced = Announcements()
        state.announce = { announced.messages.append($0) }
        state.open()
        try await settled(state)

        // Closed before the new list's first page is in, and opened again on All: nothing is said about either.
        state.setList(.snippets)
        state.close()
        state.open()
        try await settled(state)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.list, .all)
        XCTAssertEqual(announced.messages, [])
    }

    func testGoingToAllClearsFavoritesOnly() async throws {
        let fixture = try makeFixture()
        let clip = try await insert("clip", at: 1, into: fixture)
        _ = try await LibraryService(controller: fixture.harness.controller).saveAsMemo(clip.id, isFavorite: true)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.toggleFavoritesOnly()
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.facet), [.memo])

        state.setList(.all)
        try await settled(state)

        XCTAssertEqual(state.list, .all)
        XCTAssertFalse(state.favoritesOnly)
        XCTAssertTrue(state.showsRecentClips)
        XCTAssertEqual(state.selection.rows.map(\.facet), [.history])
        XCTAssertEqual(state.selection.rows.first?.savedAsMemo, true)
    }

    func testCollectionListScopesSearch() async throws {
        let fixture = try makeFixture()
        let prompts = try await CollectionService(controller: fixture.harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        let filed = try await insert("filed prompt", at: 1, into: fixture)
        let unfiled = try await insert("unfiled prompt", at: 2, into: fixture)
        let library = LibraryService(controller: fixture.harness.controller)
        let filedMemo = try await library.saveAsMemo(filed.id, collectionIDs: [prompts.value.id]).ref
        _ = try await library.saveAsMemo(unfiled.id)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        try await SearchTestSupport.waitUntil { state.collections.map(\.name) == ["Prompts"] }

        state.setList(.collection(prompts.value.id))
        try await settled(state)
        XCTAssertEqual(state.collectionName, "Prompts")
        XCTAssertEqual(state.selection.rows.map(\.ref), [filedMemo])
        XCTAssertEqual(state.selection.rows.first?.collectionIDs, [prompts.value.id])

        // A query searches within the collection.
        state.setQuery("prompt")
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.ref), [filedMemo])
        state.setQuery("unfiled")
        try await settled(state)
        XCTAssertEqual(state.selection.rows, [])
        XCTAssertEqual(state.phase, .noResults)
    }

    func testListResetsOnReopen() async throws {
        let fixture = try makeFixture()
        try await insert("clip", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        state.setList(.snippets)
        state.toggleFavoritesOnly()
        try await settled(state)
        XCTAssertEqual(state.list, .snippets)
        XCTAssertTrue(state.favoritesOnly)

        state.close()
        state.open()
        try await settled(state)

        XCTAssertEqual(state.list, .all)
        XCTAssertFalse(state.favoritesOnly)
        XCTAssertEqual(state.selection.rows.map(\.title), ["clip"])
    }

    func testIndexRebuildFallsBackForSnippetsOnly() async throws {
        let fixture = try makeFixture()
        let prompts = try await CollectionService(controller: fixture.harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        _ = try await insert("clip", at: 1, into: fixture)
        let saved = try await insert("saved", at: 2, into: fixture)
        let savedMemo = try await LibraryService(controller: fixture.harness.controller)
            .saveAsMemo(saved.id, collectionIDs: [prompts.value.id]).ref
        let snapshot = try await LibraryService(controller: fixture.harness.controller).editingSnapshot(savedMemo)
        _ = try await LibraryService(controller: fixture.harness.controller).commit(
            MemoEdit(title: "Named fallback", body: nil, expectedMemoFingerprint: snapshot.memoFingerprint),
            base: savedMemo
        )
        try await fixture.harness.consumer.synchronize()
        let rebuilding = QuickAccessServices(
            repository: fixture.services.repository,
            search: SearchService(index: fixture.harness.index, status: SearchIndexStatus(.rebuilding)),
            paste: fixture.services.paste, preview: fixture.services.preview, usage: fixture.services.usage,
            collections: fixture.services.collections
        )
        let state = QuickAccessState(services: { rebuilding })
        state.open()
        try await settled(state)
        XCTAssertNil(state.indexNotice)
        XCTAssertEqual(state.selection.rows.map(\.title), ["saved", "clip"])
        XCTAssertEqual(state.selection.rows.map(\.hasExplicitMemoTitle), [false, false])

        state.setList(.snippets)
        try await settled(state)
        // Memos are read from the store while the index rebuilds, and the toolbar says so.
        XCTAssertEqual(state.selection.rows.map(\.ref), [savedMemo])
        XCTAssertEqual(state.selection.rows.map(\.title), ["Named fallback"])
        XCTAssertEqual(state.selection.rows.map(\.hasExplicitMemoTitle), [true])
        XCTAssertEqual(state.phase, .results)
        XCTAssertEqual(state.indexNotice, .rebuilding)

        state.setList(.collection(prompts.value.id))
        try await settled(state)
        // A collection cannot be told apart without the index: an empty list that says why, not a wrong one.
        XCTAssertEqual(state.selection.rows, [])
        XCTAssertEqual(state.phase, .noResults)
        XCTAssertEqual(state.indexNotice, .rebuilding)
    }

    func testIndexUnavailableFallsBackForSnippetsOnly() async throws {
        let fixture = try makeFixture()
        let prompts = try await CollectionService(controller: fixture.harness.controller)
            .create(CollectionDraft(name: "Prompts", color: "blue"))
        _ = try await insert("clip", at: 1, into: fixture)
        let saved = try await insert("saved", at: 2, into: fixture)
        let savedMemo = try await LibraryService(controller: fixture.harness.controller)
            .saveAsMemo(saved.id, collectionIDs: [prompts.value.id]).ref
        let snapshot = try await LibraryService(controller: fixture.harness.controller).editingSnapshot(savedMemo)
        _ = try await LibraryService(controller: fixture.harness.controller).commit(
            MemoEdit(title: "Named unavailable", body: nil, expectedMemoFingerprint: snapshot.memoFingerprint),
            base: savedMemo
        )
        let unavailable = QuickAccessServices(
            repository: fixture.services.repository,
            search: SearchService(index: nil, status: SearchIndexStatus(.unavailable)),
            paste: fixture.services.paste, preview: fixture.services.preview, usage: fixture.services.usage,
            collections: fixture.services.collections
        )
        let state = QuickAccessState(services: { unavailable })
        state.open()
        try await settled(state)
        XCTAssertNil(state.indexNotice)

        state.setList(.snippets)
        try await settled(state)
        // Memos come from the store while the index is unavailable: not a false "no snippets yet".
        XCTAssertEqual(state.selection.rows.map(\.ref), [savedMemo])
        XCTAssertEqual(state.selection.rows.map(\.title), ["Named unavailable"])
        XCTAssertEqual(state.selection.rows.map(\.hasExplicitMemoTitle), [true])
        XCTAssertEqual(state.phase, .results)
        XCTAssertEqual(state.indexNotice, .searchUnavailable)

        state.setList(.collection(prompts.value.id))
        try await settled(state)
        XCTAssertEqual(state.selection.rows, [])
        XCTAssertEqual(state.phase, .noResults)
        XCTAssertEqual(state.indexNotice, .searchUnavailable)
    }

    func testAFailedCollectionsReadKeepsTheListAndSaysNothing() async throws {
        let fixture = try makeFixture()
        try await insert("clip", at: 1, into: fixture)
        let prompts = CollectionID()
        let failing = FailingCollections()
        var services = fixture.services
        services.collections = failing
        let state = QuickAccessState(services: { services })
        let announced = Announcements()
        state.announce = { announced.messages.append($0) }
        state.open()
        try await settled(state)
        try await SearchTestSupport.waitUntil { state.collectionsUnavailable }
        state.setList(.collection(prompts))
        try await settled(state)
        announced.messages.removeAll()

        state.collectionsDidChange()
        try await SearchTestSupport.waitUntil { await failing.calls == 2 }
        try await Task.sleep(for: .milliseconds(50))
        try await settled(state)

        // A read that fails says nothing about the collection: the list stays, and nothing is announced.
        XCTAssertEqual(state.list, .collection(prompts))
        XCTAssertTrue(state.collectionsUnavailable)
        XCTAssertEqual(announced.messages, [])
    }

    /// Switching lists cancels the previous list's load, so its stream ends before a page reaches the state; the
    /// generation guard covers a page already on its way. What is checked is the end state: the list chosen last.
    func testLateResultsFromPreviousListAreDropped() async throws {
        let fixture = try makeFixture()
        let clip = try await insert("clip", at: 1, into: fixture)
        _ = try await LibraryService(controller: fixture.harness.controller).saveAsMemo(clip.id)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        state.setList(.snippets)
        state.setList(.all)
        try await settled(state)
        try await searchesFinished(in: fixture)

        XCTAssertEqual(state.list, .all)
        XCTAssertEqual(state.selection.rows.map(\.facet), [.history])
    }

    func testUpdateRowMarksSavedCard() async throws {
        let fixture = try makeFixture()
        try await insert("keep", at: 1, into: fixture)
        var services = fixture.services
        services.library = LibraryService(controller: fixture.harness.controller)
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        XCTAssertEqual(state.selection.selectedRow?.savedAsMemo, false)

        await state.saveSelection(try XCTUnwrap(state.copyTarget))

        // The card says it was saved at once, without waiting for the next opening.
        XCTAssertEqual(state.saveMessage, "Saved to Snippets")
        XCTAssertEqual(state.selection.selectedRow?.savedAsMemo, true)
        XCTAssertEqual(state.selection.rows.count, 1)

        await state.undoSaveSelection()

        XCTAssertEqual(state.saveMessage, "Save undone")
        XCTAssertEqual(state.selection.selectedRow?.savedAsMemo, false)
    }

    func testRemovedCollectionFallsBackToSnippets() async throws {
        let fixture = try makeFixture()
        let collections = CollectionService(controller: fixture.harness.controller)
        let prompts = try await collections.create(CollectionDraft(name: "Prompts", color: "blue"))
        try await insert("clip", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let announced = Announcements()
        state.announce = { announced.messages.append($0) }
        state.open()
        try await settled(state)
        try await SearchTestSupport.waitUntil { state.collections.map(\.name) == ["Prompts"] }
        state.setList(.collection(prompts.value.id))
        try await settled(state)

        _ = try await collections.delete(prompts)
        state.collectionsDidChange()
        try await SearchTestSupport.waitUntil { state.collections.isEmpty }
        try await settled(state)

        // Choosing the collection says which list and how many it holds; its removal says only that it went.
        XCTAssertEqual(state.list, .snippets)
        XCTAssertEqual(announced.messages, ["Prompts, no items", "Collection removed"])
    }

    // MARK: The frequent wing

    func testAClipUsedFromKeeptideComesBeforeTheClipsCopiedEarlierAndShowsWhenItWasUsed() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-3_600)
        var clips: [ItemValue] = []
        for index in 0..<8 {
            clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        try await use(clips[0], times: 5, lastAt: clips[0].lastCopiedAt + 10, in: fixture)
        try await use(clips[1], times: 3, lastAt: clips[3].lastCopiedAt - 10, in: fixture)
        try await use(clips[2], times: 3, lastAt: clips[3].lastCopiedAt - 20, in: fixture)
        try await use(clips[3], times: 1, lastAt: clips[3].lastCopiedAt + 10, in: fixture)
        try await use(clips[4], times: 4, lastAt: Date().addingTimeInterval(-91 * 86_400), in: fixture)
        try await use(clips[7], times: 9, lastAt: clips[7].lastCopiedAt + 10, in: fixture)
        let state = QuickAccessState(services: { fixture.services })

        state.open(frequentWingFirstScreen: 3)
        try await settled(state)

        // c7 is used most, but it is among the first three recent clips; c3 was used once, and c4 not for 91 days. The
        // wing runs from the least used to the most used, which stands beside the newest clip.
        XCTAssertEqual(state.selection.rows.map(\.title),
                       ["c2", "c1", "c0", "c7", "c6", "c5", "c4", "c3", "c1", "c2", "c0"])
        XCTAssertEqual(state.selection.rows.prefix(3).map(\.frequentUses), [3, 3, 5])
        XCTAssertEqual(state.selection.frequentCount, 3)
        // The newest recent clip is selected, after the wing.
        XCTAssertEqual(state.selection.selectedRow?.title, "c7")
        XCTAssertEqual(state.selection.selectedRow?.isFrequent, false)
        XCTAssertEqual(state.selection.executableSelection, state.selection.rows[3].ref)
        // ← reaches the most used clip.
        XCTAssertEqual(state.moveSelection(by: -1), .moved)
        XCTAssertEqual(state.selection.selectedID, state.selection.rows[2].id)
        XCTAssertEqual(state.selection.selectedRow?.title, "c0")
        XCTAssertEqual(state.selection.selectedRow?.frequentUses, 5)
    }

    func testTheWingTakesTwentyAndSkipsWhatCannotShowWithoutRefilling() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-10_000)
        var used: [ItemValue] = []
        for index in 0..<23 {
            used.append(try await insert("f\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        for index in 0..<5 {
            try await insert("n\(index)", at: recentCopyOffset(100 + index, from: copyBase), into: fixture)
        }
        let usageBase = try XCTUnwrap(used.last).lastCopiedAt + 10
        for (index, clip) in used.enumerated() {
            try await use(clip, times: 2, lastAt: usageBase + Double(used.count - index) * 10, in: fixture)
        }
        // f3 leaves the history after its uses were counted.
        var gone = used[3]
        gone.historyDeletedAt = Date()
        try await fixture.harness.update(.item(gone.id), to: .item(gone))
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })

        state.open(frequentWingFirstScreen: 5)
        try await settled(state)

        // The first twenty ranks, without f3, which cannot show; f20 does not take its place. The most used, f0, stands
        // last, beside the newest clip.
        XCTAssertEqual(wing(state), (0..<20).filter { $0 != 3 }.reversed().map { "f\($0)" })

        // A type filter takes twenty again, from every candidate that matches it: f20 comes in, f21 and f22 do not.
        state.toggleKind(.text)
        try await settled(state)
        XCTAssertEqual(wing(state), (0...20).filter { $0 != 3 }.reversed().map { "f\($0)" })
    }

    func testATypeFilterFiltersBothWingsAndTakesTwentyAgain() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-10_000)
        var texts: [ItemValue] = []
        for index in 0..<20 {
            texts.append(try await insert("t\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        var links: [ItemValue] = []
        for index in 0..<2 {
            links.append(try await insert("l\(index)", types: link("https://example.com/synthetic-l\(index)"),
                                          at: recentCopyOffset(20 + index, from: copyBase), into: fixture))
        }
        for index in 0..<5 {
            try await insert("m\(index)", types: link("https://example.com/synthetic-m\(index)"),
                             at: recentCopyOffset(30 + index, from: copyBase), into: fixture)
        }
        for index in 0..<5 {
            try await insert("n\(index)", at: recentCopyOffset(40 + index, from: copyBase), into: fixture)
        }
        try await fixture.harness.consumer.synchronize()
        let usageBase = try XCTUnwrap(links.last).lastCopiedAt
        for (index, clip) in texts.enumerated() {
            try await use(clip, times: 2, lastAt: usageBase + 60 + Double(texts.count - index) * 10, in: fixture)
        }
        for (index, clip) in links.enumerated() {
            try await use(clip, times: 2, lastAt: usageBase + Double(links.count - index) * 10, in: fixture)
        }
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 5)
        try await settled(state)
        XCTAssertEqual(wing(state), (0..<20).reversed().map { "t\($0)" })

        state.toggleKind(.url)
        try await settled(state)

        // l0 and l1 rank 21st and 22nd, so only a filter brings them into the wing, l0 beside the newest link. Neither
        // is among the first five links, so each is listed in both wings.
        XCTAssertEqual(state.selection.rows.map(\.title), ["l1", "l0", "m4", "m3", "m2", "m1", "m0", "l1", "l0"])
        XCTAssertEqual(state.selection.selectedRow?.title, "m4")
    }

    func testAQueryHidesTheWingAndClearingBringsTheSameWingBack() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-3_600)
        var clips: [ItemValue] = []
        for index in 0..<8 {
            clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        // The index has the clips but not their uses, so c0 is the last result for "c": no wing hides among the first.
        try await fixture.harness.consumer.synchronize()
        try await use(clips[0], times: 2, lastAt: clips[0].lastCopiedAt + 10, in: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 3)
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0"])

        state.setQuery("c")
        try await SearchTestSupport.waitUntil { state.phase == .results && state.selection.isComplete }
        XCTAssertEqual(state.selection.rows.count, 8)
        XCTAssertFalse(state.selection.rows.contains { $0.isFrequent })

        // A use recorded while the panel is open changes nothing until it opens again (c3 is off the first screen).
        try await use(clips[3], times: 4, lastAt: clips[3].lastCopiedAt + 10, in: fixture)
        state.setQuery("  ")
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0"])
        state.clearQueryAndFilters()
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0"])
    }

    func testWithoutAFirstScreenThereIsNoWing() async throws {
        let fixture = try makeFixture()
        var clips: [ItemValue] = []
        for index in 0..<4 { clips.append(try await insert("c\(index)", at: Double(index), into: fixture)) }
        try await use(clips[0], times: 2, lastAt: Date(), in: fixture)
        let state = QuickAccessState(services: { fixture.services })

        state.open()
        try await settled(state)

        XCTAssertEqual(state.selection.rows.count, 4)
        XCTAssertEqual(state.selection.frequentCount, 0)
    }

    func testAFailedFrequentReadStillListsRecentClips() async throws {
        let usage = FailingUsage()
        let fixture = try makeFixture(usage: usage)
        for index in 0..<4 { try await insert("c\(index)", at: Double(index), into: fixture) }
        let state = QuickAccessState(services: { fixture.services })

        state.open(frequentWingFirstScreen: 3)
        try await settled(state)

        let calls = await usage.calls
        let recentCalls = await usage.recentCalls
        XCTAssertEqual(calls, 1, "The read was asked for, and failed")
        XCTAssertEqual(recentCalls, 1, "The clips used last were asked for, and the read failed")
        XCTAssertEqual(state.selection.rows.map(\.title), ["c3", "c2", "c1", "c0"])
        XCTAssertEqual(state.phase, .results)
    }

    func testTheFrequentReadAsksForTwoUsesInNinetyDaysOncePerOpening() async throws {
        let usage = RecordingUsage()
        let fixture = try makeFixture(usage: usage)
        for index in 0..<4 { try await insert("c\(index)", at: Double(index), into: fixture) }
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })

        // The first page waits for the read, so once it is listed the read has been asked for.
        state.open(frequentWingFirstScreen: 3)
        try await settled(state)
        var calls = await usage.calls
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.minimumCount, 2)
        XCTAssertEqual(call.limit, 200)
        XCTAssertEqual(call.since.timeIntervalSinceNow, -7_776_000, accuracy: 5)

        // Nothing after the opening reads it again. Each step is waited for, so a read it asked for would be counted.
        try await insert("c4", at: 4, into: fixture)
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 5 }
        state.setQuery("c")
        try await SearchTestSupport.waitUntil { state.phase == .results && state.selection.isComplete }
        state.clearQueryAndFilters()
        try await settled(state)
        state.toggleKind(.text)
        try await settled(state)
        calls = await usage.calls
        XCTAssertEqual(calls.count, 1)
        var recentLimits = await usage.recentLimits
        XCTAssertEqual(recentLimits, [QuickAccessState.recentLimit], "The clips used last are read once per opening")

        state.close()
        state.open(frequentWingFirstScreen: 3)
        try await settled(state)
        calls = await usage.calls
        XCTAssertEqual(calls.count, 2)
        recentLimits = await usage.recentLimits
        XCTAssertEqual(recentLimits, [QuickAccessState.recentLimit, QuickAccessState.recentLimit])
    }

    func testFilterPagingCountsOnlyTheRecentRows() async throws {
        let fixture = try makeFixture()
        var clips: [ItemValue] = []
        for offset in 0..<70 { clips.append(try await insert("bulk \(offset)", at: Double(offset), into: fixture)) }
        try await fixture.harness.consumer.synchronize()
        let now = Date()
        try await use(clips[0], times: 2, lastAt: now - 120, in: fixture)
        try await use(clips[1], times: 2, lastAt: now - 60, in: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 5)
        try await settled(state)
        state.toggleKind(.text)
        try await settled(state)
        XCTAssertEqual(state.selection.rows.count, 62)
        XCTAssertTrue(state.hasMoreRows)

        state.loadMoreIfNeeded(visibleRow: 61)
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 72 }

        let recent = state.selection.rows.filter { !$0.isFrequent }
        XCTAssertEqual(Set(recent.map(\.ref)).count, 70)
        XCTAssertEqual(state.selection.frequentCount, 2)
        XCTAssertFalse(state.hasMoreRows)
    }

    func testTheWingIsNoPartOfTheMatchesAFilterHasListed() async throws {
        let fixture = try makeFixture()
        var clips: [ItemValue] = []
        for offset in 0..<61 { clips.append(try await insert("bulk \(offset)", at: Double(offset), into: fixture)) }
        try await fixture.harness.consumer.synchronize()
        let now = Date()
        try await use(clips[0], times: 2, lastAt: now - 120, in: fixture)
        try await use(clips[1], times: 2, lastAt: now - 60, in: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 5)
        try await settled(state)
        state.toggleKind(.text)
        try await settled(state)

        // Sixty-two rows are listed, but only sixty of the sixty-one matches: one more is to come.
        XCTAssertEqual(state.selection.rows.count, 62)
        XCTAssertTrue(state.hasMoreRows)
        state.loadMoreIfNeeded(visibleRow: 61)
        try await SearchTestSupport.waitUntil { state.selection.rows.count == 63 }
        XCTAssertEqual(state.selection.rows.last?.title, "bulk 0")
        XCTAssertFalse(state.hasMoreRows)
    }

    func testARefreshListsTheOpeningsCandidatesAgainstTheNewFirstScreen() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-3_600)
        var clips: [ItemValue] = []
        for index in 0..<6 {
            clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        try await use(clips[0], times: 3, lastAt: clips[0].lastCopiedAt + 10, in: fixture)
        try await use(clips[3], times: 2, lastAt: clips[3].lastCopiedAt + 10, in: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 3)
        try await settled(state)
        // c3 is the last of the first three recent clips, so the wing leaves it out.
        XCTAssertEqual(wing(state), ["c0"])

        // c1 is used most from now on, which the panel does not read again; three newer clips push c3 off the first
        // screen.
        try await use(clips[1], times: 4, lastAt: clips[1].lastCopiedAt + 10, in: fixture)
        for index in 0..<3 {
            try await insert("n\(index)", at: recentCopyOffset(10 + index, from: copyBase), into: fixture)
        }
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { state.selection.rows.contains { $0.title == "n2" } }

        XCTAssertEqual(wing(state), ["c3", "c0"])
        XCTAssertEqual(state.selection.rows.prefix(2).map(\.frequentUses), [2, 3])
        // The refresh keeps the clip selected as the panel opened.
        XCTAssertEqual(state.selection.selectedRow?.title, "c5")
        XCTAssertEqual(state.selection.selectedRow?.isFrequent, false)
    }

    func testAFilterThatMatchesNoRecentClipListsNoWing() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-3_600)
        for index in 0..<4 {
            try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture)
        }
        try await fixture.harness.consumer.synchronize()
        // A link used twice, and a newer clip, neither of which the index has taken in yet.
        let frequent = try await insert("l0", types: link("https://example.com/synthetic-frequent"),
                                        at: recentCopyOffset(10, from: copyBase), into: fixture)
        try await insert("c4", at: recentCopyOffset(11, from: copyBase), into: fixture)
        // Keep the copied link on the activity list behind c4, so this fixture still exercises a separate wing row.
        try await use(frequent, times: 2, lastAt: frequent.lastCopiedAt + 10, in: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 1)
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.title), ["l0", "c4", "l0", "c3", "c2", "c1", "c0"])

        state.toggleKind(.url)
        try await settled(state)

        // The index finds no link, and a wing over no recent rows is not listed, though the link is a frequent one.
        XCTAssertEqual(state.selection.rows, [])
        XCTAssertEqual(state.phase, .noResults)
    }

    func testASearchThatCannotRunListsNoWing() async throws {
        let fixture = try makeFixture(withoutSearch: true)
        let copyBase = Date().addingTimeInterval(-3_600)
        var clips: [ItemValue] = []
        for index in 0..<4 {
            clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        try await use(clips[0], times: 2, lastAt: clips[0].lastCopiedAt + 10, in: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 3)
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0"])

        state.toggleKind(.text)
        try await settled(state)

        XCTAssertEqual(state.selection.rows, [])
        XCTAssertEqual(state.indexNotice, .searchUnavailable)
        XCTAssertEqual(state.phase, .noResults)
    }

    func testAReadStillRunningWhenThePanelClosesNeverShows() async throws {
        let usage = HeldUsage(holding: [1, 2, 3])
        let fixture = try makeFixture(usage: usage)
        var clips: [ItemValue] = []
        for index in 0..<5 { clips.append(try await insert("c\(index)", at: Double(index), into: fixture)) }
        let now = Date()
        // The first opening's read finds c0, and the second's c1.
        await usage.reply([
            [UsageSummary(itemID: clips[0].id, facet: .history, lastUsedAt: now, useCount: 5)],
            [UsageSummary(itemID: clips[1].id, facet: .history, lastUsedAt: now, useCount: 3)],
        ])
        let state = QuickAccessState(services: { fixture.services })

        state.open(frequentWingFirstScreen: 2)
        try await SearchTestSupport.waitUntil { await usage.calls == 1 }
        // A store read made now returns after any the opening's load has asked for, on the store's one queue. The first
        // page waits for the wing, so the two show together.
        _ = try await fixture.services.repository.recent(limit: 1)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(state.selection.rows, [])
        XCTAssertEqual(state.phase, .loading)

        // The panel closes and opens again while the first read is held, and that read comes back first: what it
        // found goes nowhere, and the second opening still waits for its own.
        state.close()
        state.open(frequentWingFirstScreen: 2)
        try await SearchTestSupport.waitUntil { await usage.calls == 2 }
        await usage.release(1)
        try await SearchTestSupport.waitUntil { await usage.returned == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.selection.rows, [])
        XCTAssertEqual(state.phase, .loading)
        var cancelled = await usage.returnedCancelled
        XCTAssertEqual(cancelled, 1, "Closing cancelled the first read")
        await usage.release(2)
        try await settled(state)
        XCTAssertEqual(wing(state), ["c1"])
        // Nor does the first read show later: a refresh lists the wing this opening read.
        try await insert("c5", at: 5, into: fixture)
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { state.selection.rows.contains { $0.title == "c5" } }
        XCTAssertEqual(wing(state), ["c1"])

        // A read still held when the panel closes is cancelled, with no opening after it.
        state.close()
        state.open(frequentWingFirstScreen: 2)
        try await SearchTestSupport.waitUntil { await usage.calls == 3 }
        state.close()
        await usage.release(3)
        try await SearchTestSupport.waitUntil { await usage.returned == 3 }
        cancelled = await usage.returnedCancelled
        XCTAssertEqual(cancelled, 2)
    }

    func testAClipThatArrivesWhileTheWingIsReadIsListedAndSelected() async throws {
        let usage = HeldUsage(holding: [1])
        let fixture = try makeFixture(usage: usage)
        var clips: [ItemValue] = []
        for index in 0..<5 { clips.append(try await insert("c\(index)", at: Double(index), into: fixture)) }
        await usage.reply([[UsageSummary(itemID: clips[0].id, facet: .history, lastUsedAt: Date(), useCount: 5)]])
        let state = QuickAccessState(services: { fixture.services })

        // The panel opens, and its read of the wing is held. A store read made now returns after any the opening's
        // load has asked for, on the store's one queue.
        state.open(frequentWingFirstScreen: 2)
        try await SearchTestSupport.waitUntil { await usage.calls == 1 }
        _ = try await fixture.services.repository.recent(limit: 1)
        try await Task.sleep(for: .milliseconds(50))
        // A clip arrives meanwhile, and the list refreshes before its first page has shown.
        try await insert("c5", at: 5, into: fixture)
        state.recentClipsChanged()
        _ = try await fixture.services.repository.recent(limit: 1)
        try await Task.sleep(for: .milliseconds(50))

        // Once the wing is read, the opening's page and the refresh both apply, in the order they read the clips, so
        // the last to apply has the new clip.
        await usage.release(1)
        try await settled(state)
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(state.selection.rows.map(\.title), ["c0", "c5", "c4", "c3", "c2", "c1", "c0"])
        XCTAssertEqual(state.selection.selectedRow?.title, "c5")
        XCTAssertFalse(state.selection.selectionLost)
    }

    func testAServicesChangeReadsTheWingAgain() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-3_600)
        var clips: [ItemValue] = []
        for index in 0..<5 {
            clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        try await use(clips[0], times: 2, lastAt: clips[0].lastCopiedAt + 10, in: fixture)
        let box = ServicesBox()
        let state = QuickAccessState(services: { box.services })

        // The panel opens before the library: there is nothing to list or read.
        state.open(frequentWingFirstScreen: 2)
        XCTAssertEqual(state.phase, .libraryUnavailable)
        // The library opens, which starts a session, and the session reads the wing.
        box.services = fixture.services
        state.servicesDidChange()
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0"])

        // Each services change starts a session, which reads the uses recorded since.
        try await use(clips[1], times: 3, lastAt: clips[1].lastCopiedAt + 10, in: fixture)
        state.servicesDidChange()
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0", "c1"])
    }

    func testTheWingLeavesOutTheNewestClipsTheBandShowsWholeBesideIt() async throws {
        // As medium cards on a screen 1440 pt wide: the band shows the five newest clips whole without a wing, four
        // beside a wing of one, which rests at the left end, and three beside a wing long enough to put the newest clip
        // in the middle. Eight clips, c7 the newest, and the wing each set of uses lists.
        let shownWhole = { (wing: Int) in wing == 0 ? 5 : wing == 1 ? 4 : 3 }
        func wingFor(_ uses: [(index: Int, times: Int)]) async throws -> [String] {
            let fixture = try makeFixture()
            let copyBase = Date().addingTimeInterval(-3_600)
            var clips: [ItemValue] = []
            for index in 0..<8 {
                clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
            }
            for use in uses {
                try await self.use(clips[use.index], times: use.times,
                                   lastAt: clips[use.index].lastCopiedAt + 10, in: fixture)
            }
            let state = QuickAccessState(services: { fixture.services })
            state.open(frequentWingFirstScreen: shownWhole)
            try await settled(state)
            XCTAssertEqual(state.selection.rows.count, 8 + state.selection.frequentCount)
            XCTAssertEqual(state.selection.selectedRow?.title, "c7")
            let listed = wing(state)
            state.close()
            return listed
        }

        // c3 and c2, the fifth and sixth newest: with both, the wing puts the newest clip in the middle, where only the
        // three newest are whole, so neither is left out. c3, the more used, stands beside the newest.
        let reachesTheMiddle = try await wingFor([(3, 3), (2, 2)])
        XCTAssertEqual(reachesTheMiddle, ["c2", "c3"])
        // c3 alone: a wing of one rests at the left end, where the four newest are whole, and c3 is not among them.
        let alone = try await wingFor([(3, 2)])
        XCTAssertEqual(alone, ["c3"])
        // c6 and c4, the second and fourth newest. Beside a wing that reaches the middle c6 is whole, which leaves c4
        // alone, and alone it rests at the left end, where c4 is whole too: there is no wing.
        let shortened = try await wingFor([(6, 3), (4, 2)])
        XCTAssertEqual(shortened, [])
    }

    func testARefreshThatTakesTheSelectedClipOutOfTheWingKeepsItSelectedInItsRecentRow() async throws {
        let fixture = try makeFixture()
        let copyBase = Date().addingTimeInterval(-3_600)
        var clips: [ItemValue] = []
        for index in 0..<6 {
            clips.append(try await insert("c\(index)", at: recentCopyOffset(index, from: copyBase), into: fixture))
        }
        try await use(clips[0], times: 3, lastAt: clips[0].lastCopiedAt + 10, in: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open(frequentWingFirstScreen: 3)
        try await settled(state)
        XCTAssertEqual(wing(state), ["c0"])
        state.select(try XCTUnwrap(state.selection.rows.first).id)
        XCTAssertEqual(state.selection.selectedRow?.isFrequent, true)

        // c0 is copied again, which makes it the newest clip: on the first screen, so the wing no longer lists it.
        var copied = clips[0]
        copied.lastCopiedAt = Date()
        try await fixture.harness.update(.item(copied.id), to: .item(copied))
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil {
            state.selection.rows.first { !$0.isFrequent }?.title == "c0"
        }

        // Its recent row holds the same clip, so the selection is there, ready to act on.
        XCTAssertEqual(state.selection.frequentCount, 0)
        XCTAssertEqual(state.selection.selectedRow?.title, "c0")
        XCTAssertEqual(state.selection.selectedRow?.isFrequent, false)
        XCTAssertFalse(state.selection.selectionLost)
        XCTAssertEqual(state.copyTarget?.ref, state.selection.rows.first?.ref)
    }

    // MARK: Direct paste

    func testOpeningRecordsTheTargetAndOffersPaste() async throws {
        let fake = FakeDirectPasteSystem()
        let fixture = try makeFixture(system: fake.system)
        try await insert("paste me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })

        state.open()
        try await settled(state)

        XCTAssertEqual(state.pasteTarget, .textEdit)
        XCTAssertEqual(state.directPaste, .paste(.textEdit))
        XCTAssertEqual(state.preferredDelivery, .paste)
        XCTAssertEqual(state.actions.primaryTitle, "Paste into TextEdit")
        // Opening only asks what the system allows: it never asks for access.
        XCTAssertEqual(fake.accessRequests, 0)
        XCTAssertEqual(fake.settingsOpened, 0)

        // The target goes with the session.
        state.close()
        XCTAssertNil(state.pasteTarget)
        XCTAssertNil(state.directPaste)
        XCTAssertEqual(state.preferredDelivery, .copy)
    }

    func testServicesChangingKeepsTheTargetRecordedAtOpen() async throws {
        let fake = FakeDirectPasteSystem()
        let fixture = try makeFixture(system: fake.system)
        try await insert("paste me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)

        // The library reopens while Notes is in front: the session keeps TextEdit, and the checks find it gone.
        fake.front = .notes
        state.servicesDidChange()
        try await settled(state)

        XCTAssertEqual(state.pasteTarget, .textEdit)
        XCTAssertEqual(state.directPaste, .copy(.targetChanged))
        XCTAssertEqual(state.preferredDelivery, .copy)
        XCTAssertEqual(state.actions.primaryTitle, "Copy")
    }

    func testAPanelOpenedBeforeTheLibraryOnlyCopies() async throws {
        let fake = FakeDirectPasteSystem()
        let fixture = try makeFixture(system: fake.system)
        try await insert("late library", at: 1, into: fixture)
        let box = ServicesBox()
        let state = QuickAccessState(services: { box.services })

        state.open()
        XCTAssertNil(state.pasteTarget)
        XCTAssertNil(state.directPaste)

        box.services = fixture.services
        state.servicesDidChange()
        try await settled(state)

        // The front window is read only as the panel opens, and then there was no library to read it for.
        XCTAssertNil(state.pasteTarget)
        XCTAssertEqual(state.directPaste, .copy(.noTarget))
        XCTAssertEqual(state.preferredDelivery, .copy)
        XCTAssertEqual(state.actions.primaryTitle, "Copy")
        XCTAssertEqual(fake.probes, 0)
    }

    func testReturnPastesAndReportsDispatchedAfterHiding() async throws {
        let fake = FakeDirectPasteSystem()
        let fixture = try makeFixture(system: fake.system)
        try await insert("paste me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        fake.onSend = { events.dismissalsAtSend = events.dismissals }
        state.open()
        try await settled(state)

        try await pressReturn(state)

        XCTAssertEqual(events.completions, [.dispatched])
        XCTAssertEqual(events.dismissals, 1)
        XCTAssertEqual(events.dismissalsAtSend, 1)
        XCTAssertEqual(fake.sent, [9])
        XCTAssertEqual(fixture.board.string(forType: .string), "paste me")
    }

    func testACopyCaptionNeverTurnsIntoAPaste() async throws {
        let fake = FakeDirectPasteSystem()
        fake.permitted = false
        let fixture = try makeFixture(system: fake.system)
        try await insert("copy me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        XCTAssertEqual(state.directPaste, .copy(.notPermitted))
        XCTAssertEqual(state.actions.primaryTitle, "Copy")
        XCTAssertTrue(state.actions.offersEnableDirectPaste)

        // Enable Direct Paste… is granted before Return.
        fake.grantsOnRequest = true
        fake.permitted = true
        state.requestDirectPasteAccess()
        XCTAssertEqual(fake.accessRequests, 1)
        try await pressReturn(state)

        XCTAssertEqual(events.completions, [.copied])
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(events.dismissals, 0)
        XCTAssertEqual(fixture.board.string(forType: .string), "copy me")
    }

    func testAMultiLineCommandOpensAReviewThatConfirmPastes() async throws {
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let fixture = try makeFixture(system: fake.system)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        XCTAssertEqual(state.actions.primaryTitle, "Paste Command")
        let before = fixture.board.changeCount

        try await pressReturn(state)

        let review = try XCTUnwrap(state.commandReview)
        XCTAssertEqual(review.command.text, "set -e\necho synthetic-gamma")
        XCTAssertEqual(review.confirmation.delivery, .paste)
        XCTAssertEqual(QuickAccessActions.confirmTitle(for: review), "Confirm Paste into Terminal")
        XCTAssertEqual(events.reviewChanges, 1)
        XCTAssertEqual(events.completions, [])
        XCTAssertEqual(fixture.board.changeCount, before)
        XCTAssertEqual(fake.sent, [])

        await state.confirmCommand()

        XCTAssertEqual(events.completions, [.dispatched])
        XCTAssertNil(state.commandReview)
        XCTAssertEqual(fake.sent, [9])
        XCTAssertEqual(events.dismissals, 1)
        XCTAssertEqual(fixture.board.string(forType: .string), "set -e\necho synthetic-gamma")
    }

    func testAConfirmedCopyReviewSaysWhyItDidNotPaste() async throws {
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let fixture = try makeFixture(system: fake.system)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        XCTAssertEqual(state.actions.primaryTitle, "Paste Command")

        // Secure input comes on before Return, so the command is reviewed for a copy.
        fake.secureInput = true
        try await pressReturn(state)
        let review = try XCTUnwrap(state.commandReview)
        XCTAssertEqual(QuickAccessActions.confirmTitle(for: review), "Confirm Copy Command")

        await state.confirmCommand()

        // Confirming asks again for the paste Return asked for, so the copy comes back with its reason.
        XCTAssertEqual(events.completions, [.copiedInstead(.secureInput)])
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(events.dismissals, 0)
        XCTAssertEqual(fixture.board.string(forType: .string), "set -e\necho synthetic-gamma")
    }

    func testAConfirmedCopyReviewNeverPastes() async throws {
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let fixture = try makeFixture(system: fake.system)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        fake.secureInput = true
        try await pressReturn(state)
        XCTAssertEqual(state.commandReview?.confirmation.delivery, .copy)
        let before = fixture.board.changeCount

        // Secure input goes off before the copy is confirmed: a paste could be sent now, but none was confirmed.
        fake.secureInput = false
        await state.confirmCommand()

        let renewal = try XCTUnwrap(state.commandReview)
        XCTAssertTrue(renewal.isRenewal)
        XCTAssertEqual(QuickAccessActions.confirmTitle(for: renewal), "Confirm Paste into Terminal")
        XCTAssertEqual(events.reviewChanges, 2)
        XCTAssertEqual(events.completions, [])
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(events.dismissals, 0)
        XCTAssertEqual(fixture.board.changeCount, before)
    }

    func testMovingOrLosingTheSelectionDropsTheReview() async throws {
        let gate = CopyGate()
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let fixture = try makeFixture(readGate: gate, system: fake.system)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        var delta = try await insert("delta", body: "set -u\necho synthetic-delta\n", at: 2, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        XCTAssertEqual(state.selection.rows.map(\.title), ["delta", "gamma"])
        let before = fixture.board.changeCount

        // A review that comes back after the selection moved on is not shown.
        let held = try XCTUnwrap(state.copyTarget)
        let late = Task { await state.act(on: held, mode: .original, delivery: state.preferredDelivery) }
        try await SearchTestSupport.waitUntil { await gate.entries == 1 }
        state.moveSelection(by: 1)
        await gate.open()
        await late.value
        XCTAssertNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 0)

        // Moving to another clip drops the review of the one selected before.
        try await pressReturn(state)
        XCTAssertEqual(state.commandReview?.command.text, "set -e\necho synthetic-gamma")
        XCTAssertEqual(events.reviewChanges, 1)
        state.moveSelection(by: -1)
        XCTAssertNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 2)

        // A selected clip that leaves the list takes its review along.
        try await pressReturn(state)
        XCTAssertEqual(state.commandReview?.command.text, "set -u\necho synthetic-delta")
        XCTAssertEqual(events.reviewChanges, 3)
        delta.historyDeletedAt = Date()
        try await fixture.harness.update(.item(delta.id), to: .item(delta))
        state.recentClipsChanged()
        try await SearchTestSupport.waitUntil { state.selection.selectionLost }
        XCTAssertNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 4)

        // With no review left, confirming does nothing; nothing was written or sent along the way.
        await state.confirmCommand()
        XCTAssertEqual(fixture.board.changeCount, before)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(events.completions, [])
    }

    func testANewQueryOrClosingDropsTheReview() async throws {
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let fixture = try makeFixture(system: fake.system)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        let reviewed = state.selection.selection
        try await pressReturn(state)
        XCTAssertNotNil(state.commandReview)

        // The query finds the same clip, which stays selected, but the review was made under the query before.
        state.setQuery("gamma")
        XCTAssertNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 2)
        try await SearchTestSupport.waitUntil { state.phase == .results && state.selection.isComplete }
        XCTAssertEqual(state.selection.selection, reviewed)
        XCTAssertNil(state.commandReview)

        try await pressReturn(state)
        XCTAssertNotNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 3)
        state.close()
        XCTAssertNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 4)
        XCTAssertEqual(fake.sent, [])
    }

    func testCancellingTheReviewSendsAndCopiesNothing() async throws {
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let fixture = try makeFixture(system: fake.system)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        let target = try XCTUnwrap(state.copyTarget)
        let before = fixture.board.changeCount
        await state.act(on: target, mode: .original, delivery: state.preferredDelivery)
        XCTAssertNotNil(state.commandReview)

        state.cancelCommandReview()

        XCTAssertNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 2)
        // The confirmation went with the card.
        await state.confirmCommand()
        XCTAssertEqual(fixture.board.changeCount, before)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(events.dismissals, 0)
        XCTAssertEqual(events.completions, [])
        try await Task.sleep(for: .milliseconds(100))
        let uses = try await LocalUsageStore(controller: fixture.harness.controller).summaries(for: [target.ref])
        XCTAssertEqual(uses.first?.useCount ?? 0, 0)
    }

    func testASearchThatFailsAfterItsPagesDropsTheReview() async throws {
        let gate = CopyGate()
        let fake = FakeDirectPasteSystem()
        fake.front = .terminal
        let fixture = try makeFixture(system: fake.system)
        try await insert("gamma", body: Self.multiLine, at: 1, into: fixture)
        try await fixture.harness.consumer.synchronize()
        let services = QuickAccessServices(
            repository: fixture.services.repository,
            search: SearchFailingAfterItsPages(pages: fixture.harness.service, failure: gate),
            paste: fixture.services.paste, preview: fixture.services.preview)
        let state = QuickAccessState(services: { services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        state.setQuery("gamma")
        try await SearchTestSupport.waitUntil { state.phase == .results && state.selection.isComplete }
        try await pressReturn(state)
        XCTAssertNotNil(state.commandReview)
        let before = fixture.board.changeCount

        // The search has handed over its pages, and then it fails.
        try await SearchTestSupport.waitUntil { await gate.entries == 1 }
        await gate.open()
        try await SearchTestSupport.waitUntil { state.indexNotice == .searchUnavailable }

        XCTAssertNil(state.commandReview)
        XCTAssertEqual(events.reviewChanges, 2)
        await state.confirmCommand()
        XCTAssertEqual(fixture.board.changeCount, before)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(events.completions, [])
    }

    func testAfterAskingForAccessTheNextShowingStillReportsTheSystemState() async throws {
        let fake = FakeDirectPasteSystem()
        fake.permitted = false
        let fixture = try makeFixture(system: fake.system)
        try await insert("copy me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        state.open()
        try await settled(state)
        XCTAssertEqual(state.directPaste, .copy(.notPermitted))
        XCTAssertEqual(state.actions.hint, "Direct paste is off")

        // Opening System Settings is not proof that access changed.
        state.requestDirectPasteAccess()
        state.close()
        state.open()
        try await settled(state)

        XCTAssertEqual(fake.accessRequests, 1)
        XCTAssertEqual(fake.settingsOpened, 1)
        XCTAssertEqual(state.directPaste, .copy(.notPermitted))
        XCTAssertEqual(state.actions.hint, "Direct paste is off")
        XCTAssertTrue(state.actions.offersEnableDirectPaste)
    }

    func testAShowingThatOpenedAsCopyOnlyCopiesWhateverItIsAsked() async throws {
        let fake = FakeDirectPasteSystem()
        fake.permitted = false
        let fixture = try makeFixture(system: fake.system)
        try await insert("copy me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let events = PasteEvents(state)
        state.open()
        try await settled(state)
        XCTAssertEqual(state.preferredDelivery, .copy)

        // Access arrives, and a caller asks for a paste the toolbar never offered.
        fake.permitted = true
        let target = try XCTUnwrap(state.copyTarget)
        await state.act(on: target, mode: .original, delivery: .paste)

        XCTAssertEqual(events.completions, [.copied])
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(events.dismissals, 0)
        XCTAssertEqual(fixture.board.string(forType: .string), "copy me")
    }

    func testAViewOfOnlyThePasteTargetFollowsIt() async throws {
        let fake = FakeDirectPasteSystem()
        let fixture = try makeFixture(system: fake.system)
        try await insert("paste me", at: 1, into: fixture)
        let state = QuickAccessState(services: { fixture.services })
        let changes = CallCounter()

        withObservationTracking { _ = state.pasteTarget } onChange: {
            MainActor.assumeIsolated { changes.count += 1 }
        }
        state.open()
        XCTAssertEqual(changes.count, 1, "Opening records the target")
        XCTAssertEqual(state.pasteTarget, .textEdit)
        try await settled(state)

        withObservationTracking { _ = state.pasteTarget } onChange: {
            MainActor.assumeIsolated { changes.count += 1 }
        }
        state.close()
        XCTAssertEqual(changes.count, 2, "Closing gives the target up")
        XCTAssertNil(state.pasteTarget)
    }

    /// The quick-access seed's multi-line command.
    private static let multiLine = "set -e\necho synthetic-gamma\n"

    // MARK: Link previews

    func testAFramedLinkHasItsPagesPreviewLoadedAndShown() async throws {
        let fixture = try makeFixture()
        let address = "https://example.com/articles/synthetic"
        _ = try await insert(address, types: link(address), at: 1, into: fixture)
        let loader = FakeLinkLoader()
        await loader.answer(address, with: .success(LinkPageMetadata(title: "A Synthetic Article",
                                                                      image: try png(width: 600, height: 315))))
        var loads = true
        var services = fixture.services
        services.linkPreviews = makeLinkPreviews(loader, isEnabled: { loads })
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.rows.first)
        func preview() -> LinkPreview? { state.linkPreviewer()(row) }
        try await Task.sleep(for: .milliseconds(100))
        var requested = await loader.requested
        XCTAssertEqual(requested, [], "Nothing is loaded before its card is framed")
        XCTAssertNil(preview())

        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 392, height: 300))
        try await SearchTestSupport.waitUntil { preview()?.title == "A Synthetic Article" }
        XCTAssertNotNil(preview()?.image)
        // Framed again, it isn't loaded again.
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 392, height: 300))
        try await Task.sleep(for: .milliseconds(100))
        requested = await loader.requested
        XCTAssertEqual(requested, [address])
        // Turned off, the card shows its link alone.
        loads = false
        XCTAssertNil(preview())
    }

    func testFramingALoadedLinkAgainChangesNothingItsCardReads() async throws {
        let fixture = try makeFixture()
        let address = "https://example.com/articles/framed"
        _ = try await insert(address, types: link(address), at: 1, into: fixture)
        let loader = FakeLinkLoader()
        let picture = try png(width: 600, height: 315)
        await loader.answer(address, with: .success(LinkPageMetadata(title: "Framed", image: picture)))
        var services = fixture.services
        services.linkPreviews = makeLinkPreviews(loader, isEnabled: { true })
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.rows.first)
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 392, height: 300))
        try await SearchTestSupport.waitUntil { state.linkPreviewer()(row)?.title == "Framed" }
        // The panel frames its cards as it draws them, and draws them again when what they read changes.
        let changed = ObservedChange()
        withObservationTracking { _ = state.linkPreviewer()(row) } onChange: { changed.mark() }
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 392, height: 300))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(changed.happened)
    }

    func testALinkFramedAgainOnceLoadingIsTurnedOnIsLoaded() async throws {
        let fixture = try makeFixture()
        let address = "https://example.com/later"
        _ = try await insert(address, types: link(address), at: 1, into: fixture)
        let loader = FakeLinkLoader()
        var loads = false
        var services = fixture.services
        services.linkPreviews = makeLinkPreviews(loader, isEnabled: { loads })
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.rows.first)
        // Read while loading previews is off: nothing is asked for.
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 392, height: 300))
        try await SearchTestSupport.waitUntil { state.details[row.ref] != nil }
        try await Task.sleep(for: .milliseconds(100))
        var requested = await loader.requested
        XCTAssertEqual(requested, [])
        // Turned on, the card framed again, whose details were read already, is asked for.
        loads = true
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 392, height: 300))
        try await SearchTestSupport.waitUntil { await loader.requested == [address] }
        requested = await loader.requested
        XCTAssertEqual(requested, [address])
    }

    func testALinkLongerThanItsDetailIsNeverLoaded() async throws {
        let fixture = try makeFixture()
        let address = "https://example.com/" + String(repeating: "a", count: 2_100)
        _ = try await insert("long link", types: link(address), at: 1, into: fixture)
        let loader = FakeLinkLoader()
        var services = fixture.services
        services.linkPreviews = makeLinkPreviews(loader, isEnabled: { true })
        let state = QuickAccessState(services: { services })
        state.open()
        try await settled(state)
        let row = try XCTUnwrap(state.selection.rows.first)
        state.loadDetails(for: [row.ref], frameSize: CGSize(width: 392, height: 300))
        try await SearchTestSupport.waitUntil { state.details[row.ref] != nil }
        try await Task.sleep(for: .milliseconds(150))
        let requested = await loader.requested
        XCTAssertEqual(requested, [])
        XCTAssertNil(state.linkPreviewer()(row))
    }

    /// Link previews kept in a folder of the test's own, loaded by `loader`.
    private func makeLinkPreviews(_ loader: FakeLinkLoader, isEnabled: @escaping @MainActor () -> Bool) -> LinkPreviewCenter {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Keeptide-link-cards-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return LinkPreviewCenter(loader: loader, store: LinkPreviewStore(directory: directory), isEnabled: isEnabled)
    }

    private struct Fixture {
        let harness: SearchHarness
        let board: NSPasteboard
        let services: QuickAccessServices
    }

    /// `onScanProgress`, when given, gets the progress of every search that scans rather than looks its terms up.
    /// `system` and `directPasteOnlyTo` go to the paste service; by default it has no target and only copies.
    /// The frequent wing reads the store's uses, or `usage` in their place.
    private func makeFixture(search: (any QuickAccessSearch)? = nil, withoutSearch: Bool = false,
                             withoutPreview: Bool = false,
                             readGate: CopyGate? = nil, previewGate: CopyGate? = nil,
                             onScanProgress: (@Sendable (Int64) -> Void)? = nil,
                             system: DirectPasteSystem = .unavailable,
                             directPasteOnlyTo: String? = nil,
                             usage standIn: (any QuickAccessUsage)? = nil) throws -> Fixture {
        let harness = try SearchHarness.make(in: self)
        let scanning = onScanProgress.map {
            SearchService(index: harness.index, status: harness.status, onScanProgress: $0)
        }
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let repository = ContentRepository(controller: harness.controller)
        let usage = LocalUsageStore(controller: harness.controller)
        let derivedTextStore = DerivedTextStore(controller: harness.controller)
        let paste = PasteService(pasteboard: board, read: { ref in
            await readGate?.enter()
            return try await repository.read(ref)
        }, recordUse: { try await usage.record($0) }, didWrite: { _ in }, system: system,
           directPasteOnlyTo: directPasteOnlyTo,
           readDerivedText: { try await derivedTextStore.result(for: $0, operation: $1) })
        // A paste request the panel could not hide for stops a debug build; here it fails the test instead.
        paste.reportProgrammingError = { XCTFail("Programming error: \($0)") }
        let preview = PreviewService(read: { ref in
            await previewGate?.enter()
            return try await repository.read(ref)
        })
        let selectedSearch: (any QuickAccessSearch)?
        if withoutSearch {
            selectedSearch = nil
        } else if let search {
            selectedSearch = search
        } else if let scanning {
            selectedSearch = scanning
        } else {
            selectedSearch = harness.service
        }
        let services = QuickAccessServices(repository: repository,
                                           search: selectedSearch,
                                           paste: paste, preview: withoutPreview ? nil : preview,
                                           usage: standIn ?? usage,
                                           collections: CollectionService(controller: harness.controller))
        return Fixture(harness: harness, board: board, services: services)
    }

    /// The fixture's services, with a preview service whose read of the clip `watch` has chosen hangs.
    private func servicesHolding(_ watch: ReadWatch, in fixture: Fixture) -> QuickAccessServices {
        let repository = ContentRepository(controller: fixture.harness.controller)
        var services = fixture.services
        services.preview = PreviewService(read: { ref in
            try await watch.read(ref)
            return try await repository.read(ref)
        })
        return services
    }

    /// A synthetic PNG of the given size, drawn with Core Graphics.
    private func png(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @discardableResult
    private func insert(
        _ title: String, body: String? = nil, types: [(String, Data)]? = nil, at seconds: Double,
        into fixture: Fixture
    ) async throws -> ItemValue {
        let capture = try ContentStoreFixtures.capture([types ?? [("public.utf8-plain-text", Data((body ?? title).utf8))]])
        let item = ItemValue(sourceApp: "test.source", title: title, captureID: capture.id, historyEligible: true,
                             lastCopiedAt: Date(timeIntervalSince1970: 1_000 + seconds), copyCount: 1)
        try await ContentStoreFixtures.insert(item, capture, into: fixture.harness.controller)
        return item
    }

    /// The offset accepted by `insert` for a fixture copy on a recent, widely spaced timeline. Uses can follow their
    /// own copy while later copies remain later in the recent-activity list.
    private func recentCopyOffset(_ position: Int, from base: Date) -> TimeInterval {
        base.addingTimeInterval(Double(position) * 60).timeIntervalSince1970 - 1_000
    }

    /// Records `times` successful uses of `item`'s clip in the fixture's store: the last at `lastAt`, and each earlier
    /// one a second before the one after it.
    private func use(_ item: ItemValue, times: Int, lastAt: Date, in fixture: Fixture) async throws {
        let listed = try await fixture.services.repository.recent(limit: 1000)
        let ref = try XCTUnwrap(listed.first { $0.itemID == item.id }?.history, "\(item.title) is not listed")
        let usage = LocalUsageStore(controller: fixture.harness.controller)
        for secondsBeforeLast in (0..<times).reversed() {
            try await usage.record(UseReceipt(ref: ref, occurredAt: lastAt - TimeInterval(secondsBeforeLast),
                                              outcome: .success))
        }
    }

    /// A link clip: its address as a URL and as plain text.
    private func link(_ address: String) -> [(String, Data)] {
        let data = Data(address.utf8)
        return [("public.url", data), ("public.utf8-plain-text", data)]
    }

    /// The titles of the frequent wing's rows, in order.
    private func wing(_ state: QuickAccessState) -> [String] {
        state.selection.rows.prefix { $0.isFrequent }.map(\.title)
    }

    /// A fixture whose quick access recognizes text in images with a recognizer the test drives.
    /// Keeps the store's one writer busy for half a second, so that what is read through it meanwhile waits.
    private func occupyWriter(of controller: PersistenceController) async throws -> Task<Void, any Error> {
        let holding = expectation(description: "the writer is busy")
        let busy = Task.detached {
            try await controller.perform { _ in
                holding.fulfill()
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        await fulfillment(of: [holding], timeout: 5)
        return busy
    }

    /// A fixture whose library recognizes text with a recognizer the test drives. Under another store generation, as
    /// when the library has since become another, nothing it makes is kept.
    private func makeTextFixture(keepsUnderAnotherGeneration: Bool = false,
                                 translator: ScriptedTranslator = ScriptedTranslator(),
                                 text: @escaping @Sendable (ContentRef) async throws -> String
                                     = { _ in "Synthetic text" },
                                 system: DirectPasteSystem = .unavailable, consent: SendConsent? = nil,
                                 now: @escaping () -> Date = { Date() })
        async throws -> (Fixture, ScriptedRecognizer) {
        var fixture = try makeFixture(system: system)
        let recognizer = ScriptedRecognizer()
        let controller = fixture.harness.controller
        let current = try await controller.identity()
        let identity = keepsUnderAnotherGeneration ? StoreIdentity(storeID: current.storeID, generation: UUID())
            : current
        let derivedText = DerivedTextCoordinator(
            store: DerivedTextStore(controller: controller), identity: identity,
            recognizer: recognizer, translator: translator, preferredLanguages: { ["zh-Hans-CN", "en-US"] },
            image: { _ in throw PreviewLoadError.couldNotDecodeImage }, text: text, consent: consent, now: now)
        addTeardownBlock { await derivedText.stopAndDrain() }
        var services = fixture.services
        services.derivedText = derivedText
        services.library = LibraryService(controller: controller)
        fixture = Fixture(harness: fixture.harness, board: fixture.board, services: services)
        return (fixture, recognizer)
    }

    /// Waits until the current generation has a page.
    private func settled(_ state: QuickAccessState) async throws {
        try await SearchTestSupport.waitUntil { state.phase != .loading }
    }

    /// Return, as the panel sends it: the selected clip's original formats, delivered as the toolbar said.
    private func pressReturn(_ state: QuickAccessState) async throws {
        let target = try XCTUnwrap(state.copyTarget)
        await state.act(on: target, mode: .original, delivery: state.preferredDelivery)
    }

    /// Returns once every search asked for so far has run and handed its pages to the state. The yield lets a
    /// search the state has just asked for reach the search queue. Searches run there one at a time, so one made
    /// after it finishes after it, and resumes this test only after its pages have reached the main actor.
    private func searchesFinished(in fixture: Fixture) async throws {
        await Task.yield()
        _ = try await fixture.harness.search("settle")
    }
}

private extension QuickAccessState {
    /// Opens with a first screen of `count` clips, however long the frequent wing is.
    func open(frequentWingFirstScreen count: Int) {
        open(frequentWingFirstScreen: { _ in count })
    }
}

@MainActor
private final class ServicesBox {
    var services: QuickAccessServices?
}

@MainActor
private final class Announcements {
    var messages: [String] = []
}

/// A read of the collections that always fails, and counts how often it was asked.
private actor FailingCollections: QuickAccessCollections {
    private(set) var calls = 0

    func collections() async throws -> [CollectionSummary] {
        calls += 1
        throw StoreError.closed
    }
}

@MainActor
private final class CallCounter {
    var count = 0
}

/// What the panel would see of a state's actions: each completion, each change of the command review, and each time
/// the state hides the panel for a paste. It takes the state's callbacks.
@MainActor
private final class PasteEvents {
    var completions: [QuickAccessCompletion] = []
    var reviewChanges = 0
    var dismissals = 0
    /// How many times the panel had hidden when ⌘V was sent.
    var dismissalsAtSend: Int?

    init(_ state: QuickAccessState) {
        state.onCompleted = { [weak self] in self?.completions.append($0) }
        state.onCommandReviewChanged = { [weak self] in self?.reviewChanges += 1 }
        state.dismissForPaste = { [weak self] in self?.dismissals += 1 }
    }
}

/// Counts the scanned ranges searches report, from the search queue.
private final class ScanCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func increment() {
        lock.withLock { value += 1 }
    }
}

/// Deliberately hands the state an already-loaded list larger than SearchService's legal page size, then records the
/// bounded requests used to refresh it.
private final class OversizedFirstPageSearch: QuickAccessSearch, @unchecked Sendable {
    private let lock = NSLock()
    private let results: [SearchResult]
    private var recorded: [SearchRequest] = []

    init(count: Int) {
        results = (0..<count).map { syntheticSearchResult($0, title: "clip \($0)") }
    }

    var requests: [SearchRequest] { lock.withLock { recorded } }

    func search(_ request: SearchRequest) -> AsyncThrowingStream<SearchPage, Error> {
        let call = lock.withLock { () -> Int in
            recorded.append(request)
            return recorded.count
        }
        let pageResults = call == 1
            ? results
            : Array(results.dropFirst(request.offset).prefix(request.limit))
        return AsyncThrowingStream { continuation in
            continuation.yield(SearchPage(generation: request.generation, results: pageResults,
                                          totalMatches: results.count, isComplete: true,
                                          indexState: .ready, queryWasTruncated: false))
            continuation.finish()
        }
    }
}

/// Starts with sixty of sixty-one results visible, then moves the previously unloaded result to the head so the
/// selected sixtieth row is displaced just beyond the refreshed window.
private final class DisplacingActivitySearch: QuickAccessSearch, @unchecked Sendable {
    private let lock = NSLock()
    private let original = (0..<61).map { syntheticSearchResult($0, title: "clip \($0)") }
    private var displaced = false
    private var recorded: [SearchRequest] = []

    var requests: [SearchRequest] { lock.withLock { recorded } }

    func movePreviouslyUnloadedItemToFront() {
        lock.withLock { displaced = true }
    }

    func search(_ request: SearchRequest) -> AsyncThrowingStream<SearchPage, Error> {
        let pageResults = lock.withLock { () -> [SearchResult] in
            recorded.append(request)
            let ranked = displaced ? [original[60]] + Array(original[0..<60]) : original
            return Array(ranked.dropFirst(request.offset).prefix(request.limit))
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(SearchPage(generation: request.generation, results: pageResults,
                                          totalMatches: original.count, isComplete: true,
                                          indexState: .ready, queryWasTruncated: false))
            continuation.finish()
        }
    }
}

/// Models an activity use that happened while the panel was closed and has not reached the index yet.
private final class SynchronizationAwareSearch: QuickAccessSearch, @unchecked Sendable {
    private let lock = NSLock()
    private var synchronized = false
    private var synchronizationCount = 0
    private let newer = syntheticSearchResult(20_001, title: "newer copy")
    private let used = syntheticSearchResult(20_002, title: "used while closed")

    var synchronizations: Int { lock.withLock { synchronizationCount } }

    func markSynchronized() {
        lock.withLock {
            synchronized = true
            synchronizationCount += 1
        }
    }

    func search(_ request: SearchRequest) -> AsyncThrowingStream<SearchPage, Error> {
        let pageResults = lock.withLock { synchronized ? [used, newer] : [newer, used] }
        return AsyncThrowingStream { continuation in
            continuation.yield(SearchPage(generation: request.generation, results: pageResults,
                                          totalMatches: pageResults.count, isComplete: true,
                                          indexState: .ready, queryWasTruncated: false))
            continuation.finish()
        }
    }
}

private func syntheticSearchResult(_ number: Int, title: String) -> SearchResult {
    SearchResult(
        ref: ContentRef(itemID: ItemID(), facet: .history, version: ContentVersion(),
                        digest: Data("synthetic-\(number)".utf8)),
        title: title, snippet: nil, matchedFields: [], relevance: .allTermsAnywhere, kind: .text,
        sourceApp: "test.source", lastCopiedAt: Date(timeIntervalSince1970: Double(number)),
        savedAsMemo: false, hasExplicitMemoTitle: false, isFavorite: false, collectionIDs: [],
        isPartiallyIndexed: false, isTextUnavailable: false, note: "", lastUsedAt: nil
    )
}

/// The fixture's search, except that each search, once it has handed over its pages, waits at `failure` and then
/// fails, as a search may after it has shown pages.
private struct SearchFailingAfterItsPages: QuickAccessSearch {
    let pages: SearchService
    let failure: CopyGate

    func search(_ request: SearchRequest) -> AsyncThrowingStream<SearchPage, Error> {
        AsyncThrowingStream { continuation in
            let search = Task {
                do {
                    for try await page in pages.search(request) { continuation.yield(page) }
                    await failure.enter()
                    continuation.finish(throwing: SearchIndexError.closed)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in search.cancel() }
        }
    }
}

/// Reads of the frequent clips and of the clips used last that always fail, and count how often each was asked.
private actor FailingUsage: QuickAccessUsage {
    private(set) var calls = 0
    private(set) var recentCalls = 0

    func frequent(minimumCount: Int64, since: Date, limit: Int) async throws -> [UsageSummary] {
        calls += 1
        throw StoreError.closed
    }

    func recentlyUsed(limit: Int) async throws -> [UsageSummary] {
        recentCalls += 1
        throw StoreError.closed
    }
}

/// Records each read of the frequent clips, and finds none.
private actor RecordingUsage: QuickAccessUsage {
    struct Call {
        let minimumCount: Int64
        let since: Date
        let limit: Int
    }

    private(set) var calls: [Call] = []
    /// The limit of each read of the clips used last.
    private(set) var recentLimits: [Int] = []

    func frequent(minimumCount: Int64, since: Date, limit: Int) async throws -> [UsageSummary] {
        calls.append(Call(minimumCount: minimumCount, since: since, limit: limit))
        return []
    }

    func recentlyUsed(limit: Int) async throws -> [UsageSummary] {
        recentLimits.append(limit)
        return []
    }
}

/// Answers each read of the frequent clips with the next of `replies`, or with none once they run out, and holds the
/// reads `holding` numbers, counted from 1, until the test releases each. Counts the reads that arrived, those that
/// came back, and those that came back cancelled.
private actor HeldUsage: QuickAccessUsage {
    private let holding: Set<Int>
    private var replies: [[UsageSummary]] = []
    private(set) var calls = 0
    private(set) var returned = 0
    private(set) var returnedCancelled = 0
    private var held: [Int: CheckedContinuation<Void, Never>] = [:]
    private var released: Set<Int> = []

    init(holding: Set<Int>) {
        self.holding = holding
    }

    func reply(_ replies: [[UsageSummary]]) {
        self.replies = replies
    }

    func recentlyUsed(limit: Int) async throws -> [UsageSummary] {
        []
    }

    func frequent(minimumCount: Int64, since: Date, limit: Int) async throws -> [UsageSummary] {
        calls += 1
        let call = calls
        let reply = replies.isEmpty ? [] : replies.removeFirst()
        if holding.contains(call), !released.contains(call) {
            await withCheckedContinuation { held[call] = $0 }
        }
        returned += 1
        if Task.isCancelled { returnedCancelled += 1 }
        return reply
    }

    func release(_ call: Int) {
        released.insert(call)
        held.removeValue(forKey: call)?.resume()
    }
}

/// Holds reads at their content read until the test opens it, and counts how many arrived.
private actor CopyGate {
    private(set) var entries = 0
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        entries += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

/// Holds each read until the test releases it, and records the order the reads started in and the most that
/// were held at once.
private actor DetailGate {
    private(set) var started: [ContentRef] = []
    private(set) var mostAtOnce = 0
    private var held: [ContentRef: CheckedContinuation<Void, Never>] = [:]
    private var isOpen = false

    func enter(_ ref: ContentRef) async {
        started.append(ref)
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            held[ref] = continuation
            mostAtOnce = max(mostAtOnce, held.count)
        }
    }

    func release(_ ref: ContentRef) {
        held.removeValue(forKey: ref)?.resume()
    }

    func releaseAll() {
        isOpen = true
        held.values.forEach { $0.resume() }
        held.removeAll()
    }
}

/// Makes the read of one chosen clip wait until it is cancelled, and counts the reads that waited and
/// the ones that were cancelled while waiting.
private actor ReadWatch {
    private var chosen: ContentRef?
    private(set) var waiting = 0
    private(set) var cancelled = 0

    func choose(_ ref: ContentRef) {
        chosen = ref
    }

    func read(_ ref: ContentRef) async throws {
        guard ref == chosen else { return }
        waiting += 1
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            cancelled += 1
            throw error
        }
    }
}

/// The initial fitted preview returns, while the explicit original read waits until
/// selection or closing cancels it. Later selection previews return immediately.
private actor SecondReadCancellationGate {
    private var calls = 0
    private(set) var waiting = 0
    private(set) var cancelled = 0

    func enter() async throws {
        calls += 1
        guard calls == 2 else { return }
        waiting += 1
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            cancelled += 1
            throw error
        }
    }
}

/// Holds the first and second explicit original reads. The first intentionally
/// ignores cancellation until released, reproducing a late completion after the
/// panel has closed and reopened on the same content reference.
private actor SameReferenceOriginalReadGate {
    private var calls = 0
    private var waiting: Set<Int> = []
    private var returned: Set<Int> = []
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]

    func enter() async {
        calls += 1
        let call = calls
        guard call == 2 || call == 4 else { return }
        waiting.insert(call)
        await withCheckedContinuation { continuation in
            continuations[call] = continuation
        }
        waiting.remove(call)
        returned.insert(call)
    }

    func isWaiting(call: Int) -> Bool { waiting.contains(call) }

    func didReturn(call: Int) -> Bool { returned.contains(call) }

    func release(call: Int) {
        continuations.removeValue(forKey: call)?.resume()
    }
}

/// Whether an observed change happened.
private final class ObservedChange: @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false

    var happened: Bool { lock.withLock { changed } }

    func mark() { lock.withLock { changed = true } }
}

/// How many times something was asked for, from any thread.
private final class AskedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0

    func note() {
        lock.withLock { asked += 1 }
    }

    var count: Int { lock.withLock { asked } }
}

/// The engine Settings › AI gives a task, which a test changes as a person would.
@MainActor
private final class ChosenForTask {
    var engine: (any ChosenEngine)?
}

/// The engines With menus offer each task, which a test changes as a person would change Settings › AI.
@MainActor
private final class OfferedEngines {
    var options: [DerivedTextOperation: [RequestEngineOption]] = [:]
}
