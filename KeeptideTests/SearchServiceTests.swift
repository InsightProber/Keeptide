import Foundation
import XCTest
@testable import Keeptide

final class SearchServiceTests: XCTestCase {
    func testInFlightScanCannotPublishResultsAfterDiskPressureSuspendsSearch() async throws {
        let (_, index, status) = try makeService(
            (0..<300).map { SearchTestSupport.document(body: "贴板 \($0)") },
            in: SearchTestSupport.directory()
        )
        let service = SearchService(index: index, status: status, scanChunkSize: 100, onScanProgress: { _ in
            status.suspend()
            do { try index.evictForDiskPressure() } catch { XCTFail("Synthetic eviction failed: \(error)") }
            // A late consumer completion must not make the retired index available.
            status.finishPass(startedAt: status.pendingMark)
            status.update(.ready)
        })
        var pages: [SearchPage] = []
        for try await page in service.search(request("贴板")) { pages.append(page) }
        XCTAssertEqual(pages.count, 1)
        XCTAssertEqual(pages.first?.indexState, .unavailable)
        XCTAssertEqual(pages.first?.results.count, 0)
        XCTAssertEqual(pages.first?.isComplete, true)
        XCTAssertEqual(status.state, .unavailable)
    }

    func testShortChineseQueryFindsSubstringInLongerWord() async throws {
        let service = try makeService([SearchTestSupport.document(body: "中文剪贴板")])

        for query in ["贴板", "剪贴", "板", "剪贴板"] {
            let page = try await lastPage(service, request(query))
            XCTAssertEqual(page.totalMatches, 1, query)
            XCTAssertTrue(page.isComplete, query)
        }
    }

    func testShortQueryScansEveryCandidateNotJustRecent() async throws {
        var documents = (0..<4_999).map { offset in
            SearchTestSupport.document(body: "filler text \(offset)",
                                       lastCopiedAt: Date(timeIntervalSince1970: Double(10_000 - offset)))
        }
        let oldest = SearchTestSupport.document(body: "历史贴板记录", lastCopiedAt: Date(timeIntervalSince1970: 1))
        documents.append(oldest)
        let service = try makeService(documents)

        let page = try await lastPage(service, request("贴板"))

        XCTAssertEqual(page.totalMatches, 1)
        XCTAssertEqual(page.results.map(\.ref), [oldest.ref])
    }

    func testLiteralInputsNeverActAsSyntax() async throws {
        let service = try makeService([SearchTestSupport.document(body: #"100% done_ok -- "quoted" NEAR(x) OR"#)])
        let expected: [(String, Int)] = [
            ("100%", 1), ("_ok", 1), ("%", 1), (#""quoted""#, 1), ("near(x)", 1), ("--", 1), ("OR", 1),
            ("*", 0), ("^x", 0), ("\"", 1), ("NEAR(y)", 0),
        ]

        for (query, count) in expected {
            let page = try await lastPage(service, request(query))
            XCTAssertEqual(page.totalMatches, count, query)
        }
    }

    func testEmojiAndZWJQueries() async throws {
        let service = try makeService([SearchTestSupport.document(body: "deploy 😀 done 👨‍👩‍👧 family")])

        let single = try await lastPage(service, request("😀"))
        let family = try await lastPage(service, request("👨‍👩‍👧"))

        XCTAssertEqual(single.totalMatches, 1)
        XCTAssertEqual(family.totalMatches, 1)
    }

    func testMultipleTermsMustAllMatchAcrossFields() async throws {
        let service = try makeService([SearchTestSupport.document(title: "Deploy", body: "kubectl apply")])

        let both = try await lastPage(service, request("deploy kubectl"))
        let missing = try await lastPage(service, request("deploy helm"))

        XCTAssertEqual(both.totalMatches, 1)
        XCTAssertEqual(both.results.first?.matchedFields, [.title, .body])
        XCTAssertEqual(missing.totalMatches, 0)
    }

    func testScopeFoldingAndMemoFacetBinding() async throws {
        let inherited = SearchDocumentBuilder.documents(for: input(body: "kubectl rollout restart", memo: .inherited))
        let owned = SearchDocumentBuilder.documents(for: input(body: "helm rollout history", memo: .owned("helm rollout edited")))
        let service = try makeService(inherited + owned)

        let all = try await lastPage(service, request("kubectl rollout"))
        let memo = try await lastPage(service, request("kubectl rollout", scope: .memo))
        let history = try await lastPage(service, request("kubectl rollout", scope: .history))
        let ownedAll = try await lastPage(service, request("helm rollout"))

        XCTAssertEqual(all.results.map(\.ref.facet), [.history])
        XCTAssertEqual(all.results.first?.savedAsMemo, true)
        XCTAssertEqual(all.results.first?.hasExplicitMemoTitle, true)
        XCTAssertEqual(memo.results.map(\.ref.facet), [.memo])
        XCTAssertEqual(history.results.map(\.ref.facet), [.history])
        XCTAssertEqual(Set(ownedAll.results.map(\.ref.facet)), [.history, .memo])
    }

    func testHugeTermListStillSearchesAndReportsTruncation() async throws {
        let service = try makeService([SearchTestSupport.document(body: (0..<100).map(String.init).joined(separator: " "))])

        let page = try await lastPage(service, request((0..<2_000).map(String.init).joined(separator: " ")))
        let normal = try await lastPage(service, request("42"))

        XCTAssertNotEqual(page.indexState, .unavailable)
        XCTAssertTrue(page.queryWasTruncated)
        XCTAssertTrue(page.isComplete)
        XCTAssertEqual(page.totalMatches, 1)
        XCTAssertFalse(normal.queryWasTruncated)
    }

    func testScanAndIndexedPathsRankIdenticalCandidatesIdentically() async throws {
        let documents = (0..<30).map { offset in
            SearchTestSupport.document(body: "abc row \(offset)",
                                       lastCopiedAt: Date(timeIntervalSince1970: Double(offset % 3)))
        }
        let usage = documents.enumerated().compactMap { offset, document -> UsageSummary? in
            offset % 4 == 0 ? usageSummary(document, count: Int64(offset % 8)) : nil
        }
        let service = try makeService(documents, usage: usage)

        let indexed = try await lastPage(service, request("abc"))
        let scanned = try await lastPage(service, request("ab"))

        XCTAssertEqual(indexed.totalMatches, 30)
        XCTAssertEqual(scanned.results.map(\.ref), indexed.results.map(\.ref))
    }

    func testInvisibleCharactersInQueryDoNotHideMatches() async throws {
        let service = try makeService([SearchTestSupport.document(body: "kubectl get pods")])

        let page = try await lastPage(service, request("\u{200B}kubectl"))

        XCTAssertEqual(page.totalMatches, 1)
    }

    func testUnavailableStatusNeverServesStaleIndexContent() async throws {
        let directory = SearchTestSupport.directory()
        let (service, _, status) = try makeService([SearchTestSupport.document(body: "deleted clip body")], in: directory)
        status.update(.unavailable)

        let page = try await lastPage(service, request("deleted"))

        XCTAssertEqual(page.results, [])
        XCTAssertEqual(page.totalMatches, 0)
        XCTAssertTrue(page.isComplete)
        XCTAssertEqual(page.indexState, .unavailable)
    }

    func testSameTextInDifferentItemsIsNotFolded() async throws {
        let first = SearchTestSupport.document(body: "echo hello")
        let second = SearchTestSupport.document(body: "echo hello")
        let service = try makeService([first, second])

        let page = try await lastPage(service, request("echo hello"))

        XCTAssertEqual(page.totalMatches, 2)
        XCTAssertEqual(Set(page.results.map(\.ref.itemID)), [first.ref.itemID, second.ref.itemID])
    }

    func testCollectionFilterReturnsOnlyMemoDocuments() async throws {
        let collection = CollectionID()
        let historyOnly = SearchTestSupport.document(body: "shared word")
        let filed = SearchTestSupport.document(facet: .memo, body: "shared word", memoID: UUID(), collectionID: collection)
        let unfiled = SearchTestSupport.document(facet: .memo, body: "shared word", memoID: UUID())
        let service = try makeService([historyOnly, filed, unfiled])

        let inCollection = try await lastPage(service, request("shared", collection: .collection(collection)))
        let uncategorized = try await lastPage(service, request("shared", collection: .uncategorized))
        let browseUncategorized = try await lastPage(service, request("", collection: .uncategorized))

        XCTAssertEqual(inCollection.results.map(\.ref), [filed.ref])
        XCTAssertEqual(uncategorized.results.map(\.ref), [unfiled.ref])
        XCTAssertEqual(browseUncategorized.results.map(\.ref), [unfiled.ref])
    }

    func testBrowseOrdersByLastUseWhenRequested() async throws {
        let oldest = SearchTestSupport.document(facet: .memo, title: "oldest", memoID: UUID(),
                                                lastCopiedAt: Date(timeIntervalSince1970: 1_000))
        let middle = SearchTestSupport.document(facet: .memo, title: "middle", memoID: UUID(),
                                                lastCopiedAt: Date(timeIntervalSince1970: 2_000))
        let newest = SearchTestSupport.document(facet: .memo, title: "newest", memoID: UUID(),
                                                lastCopiedAt: Date(timeIntervalSince1970: 3_000))
        // The last use stands in for the copy time outright: neither a use count nor a use that predates the copy
        // ranks a document higher.
        let usage = [
            UsageSummary(itemID: oldest.ref.itemID, facet: .memo,
                         lastUsedAt: Date(timeIntervalSince1970: 5_000), useCount: 1),
            UsageSummary(itemID: middle.ref.itemID, facet: .memo,
                         lastUsedAt: Date(timeIntervalSince1970: 1_500), useCount: 9),
        ]
        let service = try makeService([oldest, middle, newest], usage: usage)

        let byUse = try await lastPage(service, request("", scope: .memo, order: .lastUsed))
        let byCopy = try await lastPage(service, request("", scope: .memo))

        XCTAssertEqual(byUse.results.map(\.ref), [oldest.ref, newest.ref, middle.ref])
        XCTAssertEqual(byCopy.results.map(\.ref), [newest.ref, middle.ref, oldest.ref])
        // Each result says when it was last used, so a list can show the time it is ordered by.
        XCTAssertEqual(byUse.results.map(\.lastUsedAt), [
            Date(timeIntervalSince1970: 5_000), nil, Date(timeIntervalSince1970: 1_500),
        ])
    }

    func testBrowseLastActivityUsesTheLaterCopyOrUseWithoutChangingLastUsed() async throws {
        let usedLater = SearchTestSupport.document(title: "used later",
                                                   lastCopiedAt: Date(timeIntervalSince1970: 100))
        let copiedLater = SearchTestSupport.document(title: "copied later",
                                                     lastCopiedAt: Date(timeIntervalSince1970: 200))
        let usage = [
            UsageSummary(itemID: usedLater.ref.itemID, facet: .history,
                         lastUsedAt: Date(timeIntervalSince1970: 150), useCount: 1),
            UsageSummary(itemID: copiedLater.ref.itemID, facet: .history,
                         lastUsedAt: Date(timeIntervalSince1970: 50), useCount: 1),
        ]
        let service = try makeService([usedLater, copiedLater], usage: usage)

        let activity = try await lastPage(service, request("", order: .lastActivity))
        let use = try await lastPage(service, request("", order: .lastUsed))

        XCTAssertEqual(activity.results.map(\.ref), [copiedLater.ref, usedLater.ref])
        XCTAssertEqual(use.results.map(\.ref), [usedLater.ref, copiedLater.ref])
    }

    func testBrowseLastActivityBreaksEqualActivityTimesByItemID() async throws {
        let lowerID = ItemID(rawValue: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")))
        let higherID = ItemID(rawValue: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")))
        let lower = SearchTestSupport.document(
            itemID: lowerID, title: "lower ID", lastCopiedAt: Date(timeIntervalSince1970: 200)
        )
        let higher = SearchTestSupport.document(
            itemID: higherID, title: "higher ID", lastCopiedAt: Date(timeIntervalSince1970: 300)
        )
        let usedAt = Date(timeIntervalSince1970: 500)
        let usage = [
            UsageSummary(itemID: lowerID, facet: .history, lastUsedAt: usedAt, useCount: 1),
            UsageSummary(itemID: higherID, facet: .history, lastUsedAt: usedAt, useCount: 1),
        ]
        let service = try makeService([higher, lower], usage: usage)

        let activity = try await lastPage(service, request("", order: .lastActivity))

        XCTAssertEqual(activity.results.map(\.ref), [lower.ref, higher.ref])
    }

    func testCountsGiveEachListItsRowsInOnePass() async throws {
        let prompts = CollectionID()
        let drafts = CollectionID()
        func memo(in collection: CollectionID?, favorite: Bool = false) -> SearchDocument {
            var document = SearchTestSupport.document(facet: .memo, body: "synthetic", memoID: UUID(),
                                                      collectionID: collection)
            document.isFavorite = favorite
            return document
        }
        let service = try makeService([
            SearchTestSupport.document(body: "clip one"), SearchTestSupport.document(body: "clip two"),
            memo(in: nil, favorite: true), memo(in: nil),
            memo(in: prompts), memo(in: prompts, favorite: true), memo(in: drafts),
        ])

        let counts = await service.counts()

        XCTAssertEqual(counts, LibraryCounts(clips: 2, snippets: 5, favorites: 2, unfiled: 2,
                                             collections: [prompts: 2, drafts: 1]))
    }

    func testCountsAreWithheldWhileTheIndexCannotGiveTrueOnes() async throws {
        let (service, _, status) = try makeService([SearchTestSupport.document(body: "clip")],
                                                   in: SearchTestSupport.directory())
        status.update(.rebuilding)
        let rebuilding = await service.counts()
        XCTAssertNil(rebuilding)
        status.update(.unavailable)
        let unavailable = await service.counts()
        XCTAssertNil(unavailable)
        status.update(.updating)
        let updating = await service.counts()
        XCTAssertEqual(updating?.clips, 1)
    }

    func testSourceAppsAreTheListsOwnMostRowsFirst() async throws {
        let service = try makeService([
            SearchTestSupport.document(body: "a", sourceApp: "com.example.editor"),
            SearchTestSupport.document(body: "b", sourceApp: "com.example.browser"),
            SearchTestSupport.document(body: "c", sourceApp: "com.example.browser"),
            SearchTestSupport.document(body: "d", sourceApp: nil),
            SearchTestSupport.document(facet: .memo, body: "e", memoID: UUID(), sourceApp: "com.example.notes"),
        ])

        // The list's own apps, whatever the query or the source app already chosen.
        var clips = request("b", scope: .history)
        clips.sourceApp = "com.example.editor"
        let clipApps = await service.sourceApps(of: clips)
        XCTAssertEqual(clipApps, ["com.example.browser", "com.example.editor"])
        let snippetApps = await service.sourceApps(of: request("", scope: .memo))
        XCTAssertEqual(snippetApps, ["com.example.notes"])
    }

    /// The sidebar counts every snippet in one GROUP BY. The time is printed for the PR; the bound only catches a
    /// count that stopped using one pass.
    func testCountingTenThousandSnippetsIsQuick() async throws {
        let collections = (0..<20).map { _ in CollectionID() }
        let documents = (0..<10_000).map { index -> SearchDocument in
            var document = SearchTestSupport.document(
                facet: .memo, title: "Synthetic snippet \(index)", body: "body \(index)", memoID: UUID(),
                collectionID: index % 4 == 0 ? nil : collections[index % collections.count]
            )
            document.isFavorite = index % 7 == 0
            return document
        }
        let service = try makeService(documents)

        _ = await service.counts() // The first read opens and warms the file.
        let clock = ContinuousClock()
        var counts: LibraryCounts?
        let elapsed = await clock.measure { counts = await service.counts() }

        print("Counting 10,000 snippets took \(elapsed)")
        XCTAssertEqual(counts?.snippets, 10_000)
        XCTAssertEqual(counts?.unfiled, 2_500)
        XCTAssertLessThan(elapsed, .milliseconds(500))
    }

    func testResultsCarryTheirNote() async throws {
        let noted = SearchTestSupport.document(facet: .memo, body: "noted body", note: "Run before deploys",
                                               memoID: UUID())
        let service = try makeService([noted])

        let page = try await lastPage(service, request("", scope: .memo))

        XCTAssertEqual(page.results.map(\.note), ["Run before deploys"])
    }

    func testASnippetInSeveralCollectionsIsListedAndCountedInEachAndIsNotUnfiled() async throws {
        let prompts = CollectionID()
        let shell = CollectionID()
        let both = SearchTestSupport.document(facet: .memo, body: "deploy both", memoID: UUID(),
                                              collectionIDs: [prompts, shell])
        let onlyShell = SearchTestSupport.document(facet: .memo, body: "deploy shell", memoID: UUID(),
                                                   collectionID: shell)
        let unfiled = SearchTestSupport.document(facet: .memo, body: "deploy loose", memoID: UUID())
        let service = try makeService([both, onlyShell, unfiled])

        let inPrompts = try await lastPage(service, request("deploy", collection: .collection(prompts)))
        let inShell = try await lastPage(service, request("", collection: .collection(shell)))
        let loose = try await lastPage(service, request("deploy", collection: .uncategorized))
        let all = try await lastPage(service, request("", scope: .memo))
        let counts = await service.counts()

        XCTAssertEqual(inPrompts.results.map(\.ref), [both.ref])
        XCTAssertEqual(Set(inShell.results.map(\.ref)), [both.ref, onlyShell.ref])
        XCTAssertEqual(inShell.totalMatches, 2)
        XCTAssertEqual(loose.results.map(\.ref), [unfiled.ref])
        XCTAssertEqual(all.totalMatches, 3)
        XCTAssertEqual(all.results.first { $0.ref == both.ref }?.collectionIDs, CollectionID.sorted([prompts, shell]))
        XCTAssertEqual(counts?.snippets, 3)
        XCTAssertEqual(counts?.unfiled, 1)
        XCTAssertEqual(counts?.collections, [prompts: 1, shell: 2])
    }

    func testResultsCarryTheirCollection() async throws {
        let collection = CollectionID()
        let filed = SearchTestSupport.document(facet: .memo, body: "filed", memoID: UUID(), collectionID: collection)
        let unfiled = SearchTestSupport.document(facet: .memo, body: "unfiled", memoID: UUID())
        let service = try makeService([filed, unfiled])

        let page = try await lastPage(service, request("", scope: .memo))

        XCTAssertEqual(Dictionary(uniqueKeysWithValues: page.results.map { ($0.ref, $0.collectionIDs) }),
                       [filed.ref: [collection], unfiled.ref: []])
    }

    func testKindAndSourceFilters() async throws {
        let text = SearchTestSupport.document(body: "release notes", kind: .text, sourceApp: "com.apple.Notes")
        let link = SearchTestSupport.document(body: "release page", kind: .url, sourceApp: "com.apple.Safari")
        let image = SearchTestSupport.document(title: "release screenshot", kind: .image, sourceApp: "com.apple.Terminal")
        let service = try makeService([text, link, image])

        let urls = try await lastPage(service, request("release", kinds: [.url]))
        let terminal = try await lastPage(service, request("release", sourceApp: "com.apple.Terminal"))

        XCTAssertEqual(urls.results.map(\.ref), [link.ref])
        XCTAssertEqual(terminal.results.map(\.ref), [image.ref])
    }

    func testRelevanceTiersOrderResults() async throws {
        let documents = [
            SearchTestSupport.document(title: "Network", body: "port then lsof"),
            SearchTestSupport.document(title: "Network", body: "use lsof port 8080"),
            SearchTestSupport.document(title: "port: lsof"),
            SearchTestSupport.document(title: "lsof port usage"),
            SearchTestSupport.document(title: "lsof port"),
        ]
        let service = try makeService(documents)

        let page = try await lastPage(service, request("lsof port"))

        XCTAssertEqual(page.results.map(\.relevance),
                       [.exactMatch, .titlePrefix, .titleContainsAll, .contiguousPhrase, .allTermsAnywhere])
        XCTAssertEqual(page.results.map(\.ref), documents.reversed().map(\.ref))
    }

    func testUsageOrdersWithinTierButNeverAcrossTiers() async throws {
        let rarelyUsed = SearchTestSupport.document(body: "deploy script x")
        let oftenUsed = SearchTestSupport.document(body: "deploy script y")
        let heavilyUsedWeak = SearchTestSupport.document(body: "redeploy later")
        let exactUnused = SearchTestSupport.document(title: "deploy")
        let usage = [
            usageSummary(rarelyUsed, count: 1),
            usageSummary(oftenUsed, count: 5),
            usageSummary(heavilyUsedWeak, count: 100),
        ]
        let service = try makeService([rarelyUsed, oftenUsed, heavilyUsedWeak, exactUnused], usage: usage)

        let page = try await lastPage(service, request("deploy"))

        XCTAssertEqual(page.results.map(\.ref), [exactUnused.ref, heavilyUsedWeak.ref, oftenUsed.ref, rarelyUsed.ref])
    }

    func testPagingWindowsConcatenateToFullRanking() async throws {
        let service = try makeService((0..<25).map { SearchTestSupport.document(body: "page item \($0)") })

        let full = try await lastPage(service, request("page", limit: 1_000))
        var windows: [ContentRef] = []
        for offset in stride(from: 0, to: 30, by: 10) {
            let page = try await lastPage(service, request("page", offset: offset, limit: 10))
            XCTAssertEqual(page.totalMatches, 25)
            windows += page.results.map(\.ref)
        }

        XCTAssertEqual(full.results.count, 25)
        XCTAssertEqual(windows, full.results.map(\.ref))
        for invalid in [request("page", limit: 0), request("page", limit: 1_001), request("page", offset: -1)] {
            do {
                _ = try await lastPage(service, invalid)
                XCTFail("Invalid paging was accepted")
            } catch {
                XCTAssertEqual(error as? SearchError, .invalidRequest)
            }
        }
    }

    func testSnippetComesFromOriginalTextAroundMatch() async throws {
        let body = String(repeating: "filler ", count: 800) + "The Quick Brown FOX jumps over"
        let service = try makeService([SearchTestSupport.document(body: body)])

        let page = try await lastPage(service, request("brown fox"))
        let snippet = try XCTUnwrap(page.results.first?.snippet)
        let text = snippet.text as NSString

        XCTAssertTrue(snippet.text.hasPrefix("…"))
        XCTAssertTrue(snippet.text.contains("Brown FOX"))
        XCTAssertEqual(snippet.highlights.map { text.substring(with: NSRange($0)) }, ["Brown", "FOX"])
    }

    func testTitleOnlyMatchFallsBackToBodyStart() async throws {
        let service = try makeService([SearchTestSupport.document(title: "Release checklist", body: "\nline one\nline two")])

        let result = try await lastPage(service, request("checklist")).results.first

        XCTAssertEqual(result?.snippet?.text, "line one")
        XCTAssertEqual(result?.snippet?.highlights, [])
        XCTAssertEqual(result?.matchedFields, [.title])
    }

    func testPartiallyIndexedResultIsFlagged() async throws {
        let service = try makeService([SearchTestSupport.document(body: "partial body", bodyPartial: true)])

        let result = try await lastPage(service, request("partial")).results.first

        XCTAssertEqual(result?.isPartiallyIndexed, true)
    }

    func testCancellationStopsShortScanAndNextSearchSucceeds() async throws {
        let progress = ScanProgress()
        let service = try makeService((0..<30_000).map { SearchTestSupport.document(body: "row \($0) 贴板") },
                                      chunk: 100, onScanProgress: { _ in progress.record() })
        let query = request("贴板")
        let consumer = Task { () -> [SearchPage] in
            var pages: [SearchPage] = []
            for try await page in service.search(query) {
                pages.append(page)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return pages
        }

        let received = try await consumer.value
        try await SearchTestSupport.waitUntil { progress.isIdle(for: .milliseconds(200)) }
        let scannedRanges = progress.count
        let fresh = try await lastPage(service, query)

        XCTAssertEqual(received.count, 1)
        XCTAssertLessThan(scannedRanges, 300, "30,000 rows in ranges of 100 must stop well before the end")
        XCTAssertEqual(fresh.totalMatches, 30_000)
        XCTAssertTrue(fresh.isComplete)
    }

    func testShortScanEmitsIncrementalPagesBeforeCompletion() async throws {
        let service = try makeService((0..<1_000).map { SearchTestSupport.document(body: "chunk \($0) 贴板") },
                                      chunk: 100)

        var pages: [SearchPage] = []
        for try await page in service.search(request("贴板")) { pages.append(page) }

        XCTAssertEqual(pages.first?.isComplete, false)
        XCTAssertEqual(pages.last?.isComplete, true)
        XCTAssertEqual(pages.last?.totalMatches, 1_000)
    }

    func testWhitespaceOnlyQueryBrowsesWithFilters() async throws {
        let older = SearchTestSupport.document(facet: .memo, title: "older", memoID: UUID(),
                                               lastCopiedAt: Date(timeIntervalSince1970: 10))
        let newer = SearchTestSupport.document(facet: .memo, title: "newer", memoID: UUID(),
                                               lastCopiedAt: Date(timeIntervalSince1970: 20))
        let history = SearchTestSupport.document(title: "history", lastCopiedAt: Date(timeIntervalSince1970: 30))
        let service = try makeService([older, newer, history])

        let page = try await lastPage(service, request("  \u{3000}\n", scope: .memo))
        let invisible = try await lastPage(service, request("\u{200B}\u{FEFF}", scope: .memo))

        XCTAssertEqual(page.results.map(\.ref), [newer.ref, older.ref])
        XCTAssertTrue(page.isComplete)
        XCTAssertEqual(page.totalMatches, 2)
        XCTAssertEqual(invisible.results.map(\.ref), [newer.ref, older.ref])
    }

    func testIndexStateAndGenerationAreReportedOnEveryPage() async throws {
        let directory = SearchTestSupport.directory()
        let (service, index, status) = try makeService([SearchTestSupport.document(body: "state body")], in: directory)
        status.update(.rebuilding)

        let rebuilding = try await lastPage(service, request("state", generation: 42))
        index.close()
        try FileManager.default.removeItem(at: directory)
        let missing = try await lastPage(service, request("state", generation: 43))
        let absent = try await lastPage(SearchService(index: nil, status: SearchIndexStatus(.ready)), request("state"))

        XCTAssertEqual(rebuilding.indexState, .rebuilding)
        XCTAssertEqual(rebuilding.generation, 42)
        XCTAssertEqual(rebuilding.totalMatches, 1)
        XCTAssertEqual(missing.indexState, .unavailable)
        XCTAssertEqual(missing.generation, 43)
        XCTAssertEqual(missing.results, [])
        XCTAssertTrue(missing.isComplete)
        XCTAssertEqual(absent.indexState, .unavailable)
    }

    // MARK: - Helpers

    private enum MemoKind {
        case inherited
        case owned(String)
    }

    private func input(body: String, memo: MemoKind) -> SearchProjectionInput {
        let itemID = ItemID()
        let captureID = UUID()
        let bytes = Data(body.utf8)
        let memoProjection: MemoProjection
        switch memo {
        case .inherited:
            memoProjection = MemoProjection(
                ref: ContentRef(itemID: itemID, facet: .memo, version: ContentVersion(rawValue: captureID),
                                digest: Data(repeating: 1, count: 32)),
                memoID: UUID(), title: "Saved", note: "", isInherited: true, body: nil
            )
        case .owned(let text):
            memoProjection = MemoProjection(
                ref: ContentRef(itemID: itemID, facet: .memo, version: ContentVersion(),
                                digest: Data(repeating: 2, count: 32)),
                memoID: UUID(), title: "Edited", note: "", isInherited: false, body: Data(text.utf8)
            )
        }
        return SearchProjectionInput(
            itemID: itemID, title: "Captured", sourceApp: "test.source", collectionIDs: [],
            lastCopiedAt: Date(timeIntervalSince1970: 100),
            history: ContentRef(itemID: itemID, facet: .history, version: ContentVersion(rawValue: captureID),
                                digest: Data(repeating: 1, count: 32)),
            memo: memoProjection, captureID: captureID, representationTypes: ["public.utf8-plain-text"],
            hasLocalReference: false, itemCount: 1, textLinksSince: .distantPast,
            textRepresentations: [TextRepresentation(
                itemIndex: 0, representationIndex: 0, typeIdentifier: "public.utf8-plain-text",
                byteCount: Int64(bytes.count), digest: ContentDigest.sha256(bytes), bytes: bytes
            )]
        )
    }

    private func usageSummary(_ document: SearchDocument, count: Int64) -> UsageSummary {
        UsageSummary(itemID: document.ref.itemID, facet: document.ref.facet,
                     lastUsedAt: Date(timeIntervalSince1970: 50), useCount: count)
    }

    func testPageReportsRebuildingWhileTheIndexFileIsMidBuild() async throws {
        let directory = SearchTestSupport.directory()
        let index = try SQLiteSearchIndex(directory: directory)
        addTeardownBlock {
            index.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let document = SearchTestSupport.document(title: "partial build")
        try index.reset(identity: SearchTestSupport.identity())
        try index.apply([IndexedItemChange(itemID: document.ref.itemID, documents: [document], recognizedResults: [:])],
                        sequence: 1, checkpoint: .keep)

        let page = try await lastPage(SearchService(index: index, status: SearchIndexStatus(.ready)),
                                      request("partial"))

        XCTAssertEqual(page.indexState, .rebuilding)
        XCTAssertEqual(page.results.map(\.ref), [document.ref])
    }

    func testSearchWorkRunsOnTheSearchQueue() async throws {
        let labels = LabelRecorder()
        let service = try makeService((0..<300).map { SearchTestSupport.document(body: "row \($0) 贴板") },
                                      chunk: 100, onScanProgress: { _ in
                                          labels.record(String(cString: __dispatch_queue_get_label(nil)))
                                      })

        _ = try await lastPage(service, request("贴板"))

        XCTAssertFalse(labels.all.isEmpty)
        XCTAssertEqual(Set(labels.all), [SearchService.queueLabel])
    }

    func testExactBodyTierChecksLengthBeforeTrimming() async throws {
        let padded = SearchTestSupport.document(body: "  ls -la\n")
        let flooded = SearchTestSupport.document(body: String(repeating: " ", count: 2_000) + "ls -la")
        let service = try makeService([padded, flooded])

        let page = try await lastPage(service, request("ls -la"))
        let relevance = Dictionary(uniqueKeysWithValues: page.results.map { ($0.ref, $0.relevance) })

        XCTAssertEqual(relevance[padded.ref], .exactMatch)
        XCTAssertEqual(relevance[flooded.ref], .contiguousPhrase)
    }

    func testTextUnavailableIsReported() async throws {
        let unreadable = SearchTestSupport.document(title: "Unreadable synthetic clip", textUnavailable: true)
        let readable = SearchTestSupport.document(title: "Readable synthetic clip")
        let service = try makeService([unreadable, readable])

        let page = try await lastPage(service, request("synthetic clip"))
        let flags = Dictionary(uniqueKeysWithValues: page.results.map { ($0.ref, $0.isTextUnavailable) })

        XCTAssertEqual(flags[unreadable.ref], true)
        XCTAssertEqual(flags[readable.ref], false)
    }

    func testFallbackSnippetMarksElision() {
        XCTAssertEqual(SearchService.snippet(window: "first line\nsecond", windowStart: 401, bodyLength: 1_000,
                                             terms: ["zzz"])?.text, "…first line")
        XCTAssertEqual(SearchService.snippet(window: "only line", windowStart: 1, bodyLength: 9,
                                             terms: ["zzz"])?.text, "only line")
    }

    private func request(
        _ query: String, scope: SearchScope = .all, kinds: Set<ContentKind> = [],
        collection: CollectionFilter? = nil, sourceApp: String? = nil, order: SearchOrder = .lastCopied,
        generation: UInt64 = 1, offset: Int = 0, limit: Int = 200
    ) -> SearchRequest {
        SearchRequest(query: query, scope: scope, kinds: kinds, collection: collection, sourceApp: sourceApp,
                      order: order, generation: generation, offset: offset, limit: limit)
    }

    private func makeService(
        _ documents: [SearchDocument], usage: [UsageSummary] = [], chunk: Int = 8_192,
        onScanProgress: (@Sendable (Int64) -> Void)? = nil
    ) throws -> SearchService {
        try makeService(documents, usage: usage, chunk: chunk, onScanProgress: onScanProgress,
                        in: SearchTestSupport.directory()).0
    }

    private func makeService(
        _ documents: [SearchDocument], usage: [UsageSummary] = [], chunk: Int = 8_192,
        onScanProgress: (@Sendable (Int64) -> Void)? = nil, in directory: URL
    ) throws -> (SearchService, SQLiteSearchIndex, SearchIndexStatus) {
        let index = try SQLiteSearchIndex(directory: directory)
        addTeardownBlock {
            index.close()
            try? FileManager.default.removeItem(at: directory)
        }
        try index.reset(identity: SearchTestSupport.identity())
        let changes = Dictionary(grouping: documents, by: \.ref.itemID.rawValue).map { itemID, documents in
            IndexedItemChange(itemID: ItemID(rawValue: itemID), documents: documents, recognizedResults: [:])
        }
        try index.apply(changes, sequence: 1, checkpoint: .keep)
        try index.finishBuild(checkpoint: nil)
        try index.replaceUsage(usage)
        let status = SearchIndexStatus(.ready)
        return (SearchService(index: index, status: status, scanChunkSize: chunk, onScanProgress: onScanProgress),
                index, status)
    }

    private func lastPage(_ service: SearchService, _ request: SearchRequest) async throws -> SearchPage {
        var last: SearchPage?
        for try await page in service.search(request) { last = page }
        return try XCTUnwrap(last)
    }
}

/// Counts scanned ranges and when the last one finished.
private final class ScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var ranges = 0
    private var last = ContinuousClock.now

    var count: Int { lock.withLock { ranges } }

    func record() {
        lock.withLock {
            ranges += 1
            last = ContinuousClock.now
        }
    }

    func isIdle(for duration: Duration) -> Bool {
        lock.withLock { ContinuousClock.now - last >= duration }
    }
}

private final class LabelRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var labels: [String] = []

    var all: [String] { lock.withLock { labels } }

    func record(_ label: String) {
        lock.withLock { labels.append(label) }
    }
}
