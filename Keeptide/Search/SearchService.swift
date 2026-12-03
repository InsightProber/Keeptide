import Foundation

enum SearchScope: String, Sendable {
    case all, history, memo
}

enum CollectionFilter: Equatable, Sendable {
    case uncategorized
    case collection(CollectionID)
}

enum SearchMatchField: String, Hashable, Sendable {
    case title, body, url, note
}

enum SearchRelevance: Int, Comparable, Sendable {
    case exactMatch, titlePrefix, titleContainsAll, contiguousPhrase, allTermsAnywhere

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

enum SearchIndexState: String, Sendable {
    case ready, updating, rebuilding, unavailable
}

enum SearchError: Error, Equatable {
    case invalidRequest
}

/// How an empty query lists its rows; a query ranks by relevance instead.
enum SearchOrder: String, Sendable {
    case lastCopied
    /// The last local use, or the copy time for a row never used. Used for snippet lists.
    case lastUsed
    /// The later of the last local use and copy time. Used for history's recent-activity list.
    case lastActivity
}

struct SearchRequest: Sendable {
    /// Literal text; never interpreted as SQL or FTS syntax.
    var query: String
    var scope: SearchScope = .all
    var kinds: Set<ContentKind> = []
    /// Collections hold memos only, so any collection filter searches memos.
    var collection: CollectionFilter?
    var sourceApp: String?
    var favoritesOnly = false
    var order: SearchOrder = .lastCopied
    var generation: UInt64
    var offset = 0
    var limit = 200
}

struct SearchSnippet: Equatable, Sendable {
    let text: String
    /// UTF-16 offsets into `text`.
    let highlights: [Range<Int>]
}

struct SearchResult: Equatable, Sendable {
    /// The only identity an action may use; re-validate before acting.
    let ref: ContentRef
    let title: String
    let snippet: SearchSnippet?
    let matchedFields: Set<SearchMatchField>
    let relevance: SearchRelevance
    let kind: ContentKind
    let sourceApp: String?
    let lastCopiedAt: Date
    let savedAsMemo: Bool
    let hasExplicitMemoTitle: Bool
    let isFavorite: Bool
    /// The memo's collections, sorted; empty for an unfiled memo and for every history row.
    let collectionIDs: [CollectionID]
    let isPartiallyIndexed: Bool
    let isTextUnavailable: Bool
    /// A memo's note as written; empty for none and for every history row.
    let note: String
    /// When this facet was last copied or pasted from Keeptide; nil if never.
    let lastUsedAt: Date?
}

struct SearchPage: Sendable {
    let generation: UInt64
    /// The `[offset, offset + limit)` window of the full ranking.
    let results: [SearchResult]
    let totalMatches: Int
    /// True once every candidate in the index has been ranked.
    let isComplete: Bool
    let indexState: SearchIndexState
    /// The query was longer than the scalar or distinct-term limit and was cut.
    let queryWasTruncated: Bool
}

final class SearchIndexStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SearchIndexState
    private var suspended = false
    private var pendingSaves = 0
    private var readFailureHandler: (@Sendable () -> Void)?

    init(_ state: SearchIndexState = .updating) {
        current = state
    }

    var state: SearchIndexState { lock.withLock { current } }

    func update(_ state: SearchIndexState) {
        lock.withLock { if !suspended { current = state } }
    }

    /// Retire this index lifetime. Late consumer completions cannot reopen it.
    func suspend() { lock.withLock { suspended = true; current = .unavailable } }

    /// Serialize the availability check with emission, so a page cannot be
    /// published after a disk-pressure transition while using an old reader.
    func publishIfAvailable(_ emit: () -> Void) throws {
        try lock.withLock {
            guard current != .unavailable else { throw SearchIndexError.closed }
            emit()
        }
    }

    /// Called synchronously for every store save: the index is now behind.
    func markPending() {
        lock.withLock {
            pendingSaves += 1
            if current == .ready { current = .updating }
        }
    }

    /// The save count a pass starts from; see `finishPass(startedAt:)`.
    var pendingMark: Int { lock.withLock { pendingSaves } }

    /// Reports `.ready` only if no save arrived after the pass started.
    func finishPass(startedAt mark: Int) {
        lock.withLock { if !suspended { current = pendingSaves == mark ? .ready : .updating } }
    }

    func setReadFailureHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { readFailureHandler = handler }
    }

    func reportReadFailure() {
        lock.withLock { readFailureHandler }?()
    }
}

/// How many rows each library list holds, as the index has them. Collections hold memos only, so the memo counts
/// are grouped by collection and favorite mark in one pass.
struct LibraryCounts: Equatable, Sendable {
    /// Recent Clips: every clip.
    var clips = 0
    /// All Snippets: every memo.
    var snippets = 0
    var favorites = 0
    /// Memos in no collection.
    var unfiled = 0
    var collections: [CollectionID: Int] = [:]
}

struct SearchService: Sendable {
    static let queueLabel = "io.github.insightprober.keeptide.search"
    /// Every search's blocking SQLite work runs here, never on Swift's cooperative pool.
    private static let queue = DispatchQueue(label: queueLabel, qos: .userInitiated)

    private let index: SQLiteSearchIndex?
    private let status: SearchIndexStatus
    private let scanChunkSize: Int
    private let onScanProgress: (@Sendable (Int64) -> Void)?

    /// `index` is nil when the index could not be created; searches then report
    /// `.unavailable`. `onScanProgress` receives the highest row id after each
    /// short-term scan range, for measurement and cancellation checks.
    init(index: SQLiteSearchIndex?, status: SearchIndexStatus, scanChunkSize: Int = 8_192,
         onScanProgress: (@Sendable (Int64) -> Void)? = nil) {
        self.index = index
        self.status = status
        self.scanChunkSize = scanChunkSize
        self.onScanProgress = onScanProgress
    }

    func search(_ request: SearchRequest) -> AsyncThrowingStream<SearchPage, Error> {
        AsyncThrowingStream { continuation in
            let cancellation = SearchCancellation()
            continuation.onTermination = { _ in cancellation.cancel() }
            Self.queue.async {
                do {
                    try execute(request, cancellation) { continuation.yield($0) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func execute(
        _ request: SearchRequest, _ cancellation: SearchCancellation, emit: (SearchPage) -> Void
    ) throws {
        guard (1...1_000).contains(request.limit), request.offset >= 0 else { throw SearchError.invalidRequest }
        let query = ParsedQuery(request.query)
        let unavailable = SearchPage(generation: request.generation, results: [], totalMatches: 0, isComplete: true,
                                     indexState: .unavailable, queryWasTruncated: query.wasTruncated)
        guard !cancellation.isCancelled else { throw CancellationError() }
        // An index that cannot be written may still hold deleted clips, so it is not read.
        guard let index, status.state != .unavailable, let reader = try? index.openReader() else {
            emit(unavailable)
            return
        }
        defer { reader.close() }
        guard cancellation.attach(reader) else { throw CancellationError() }
        defer { cancellation.detach() }
        func publish(_ page: SearchPage) throws { try status.publishIfAvailable { emit(page) } }
        do {
            // One snapshot per search: counts, ranks, scanned ranges and the reported
            // index state all see the same documents even while the consumer replaces them.
            try reader.snapshot {
                let state = try indexState(reader)
                if query.isEmpty {
                    try publish(try browse(query, request, reader, state))
                } else if query.longTerms.isEmpty {
                    try scan(query, request, reader, state, cancellation, emit: publish)
                } else {
                    try publish(try ranked(query, request, reader, state))
                }
            }
        } catch let error as SearchIndexError {
            if cancellation.isCancelled { throw CancellationError() }
            if error == .corrupt { status.reportReadFailure() }
            emit(unavailable)
        }
    }

    /// The library's list counts, or nil while the index cannot give true ones: unavailable, or rebuilding, when
    /// it may hold only part of the library. A list then shows no count rather than a wrong one.
    func counts() async -> LibraryCounts? {
        await withCheckedContinuation { continuation in
            Self.queue.async { continuation.resume(returning: (try? readCounts()) ?? nil) }
        }
    }

    /// The source apps of the rows `request` lists, most rows first, at most `limit`. The request's own source app
    /// and query are left out: the Filter menu offers every app the list has.
    func sourceApps(of request: SearchRequest, limit: Int = 12) async -> [String] {
        await withCheckedContinuation { continuation in
            Self.queue.async { continuation.resume(returning: (try? readSourceApps(request, limit: limit)) ?? []) }
        }
    }

    private func readCounts() throws -> LibraryCounts? {
        guard let index, status.state != .unavailable, let reader = try? index.openReader() else { return nil }
        defer { reader.close() }
        return try reader.snapshot { () throws -> LibraryCounts? in
            guard [.ready, .updating].contains(try indexState(reader)) else { return nil }
            var counts = LibraryCounts()
            counts.clips = try count(reader.rows("SELECT count(*) FROM doc WHERE facet = 'history'", []))
            // A snippet in several collections counts once here and once in each of its collections.
            let groups = try reader.rows(
                "SELECT d.is_favorite, EXISTS (SELECT 1 FROM doc_collection c WHERE c.doc_id = d.id), count(*) "
                    + "FROM doc d WHERE d.facet = 'memo' GROUP BY 1, 2", []
            )
            for row in groups {
                guard row.count == 3, case .integer(let favorite) = row[0], case .integer(let filed) = row[1],
                      case .integer(let total) = row[2] else {
                    throw SearchIndexError.corrupt
                }
                counts.snippets += Int(total)
                if favorite != 0 { counts.favorites += Int(total) }
                if filed == 0 { counts.unfiled += Int(total) }
            }
            let members = try reader.rows(
                "SELECT c.collection_id, count(*) FROM doc_collection c JOIN doc d ON d.id = c.doc_id "
                    + "WHERE d.facet = 'memo' GROUP BY c.collection_id", []
            )
            for row in members {
                guard row.count == 2, let id = row[0].uuid, case .integer(let total) = row[1] else {
                    throw SearchIndexError.corrupt
                }
                counts.collections[CollectionID(rawValue: id)] = Int(total)
            }
            return counts
        }
    }

    private func readSourceApps(_ request: SearchRequest, limit: Int) throws -> [String] {
        guard let index, status.state != .unavailable, let reader = try? index.openReader() else { return [] }
        defer { reader.close() }
        var listing = request
        listing.query = ""
        listing.sourceApp = nil
        var builder = SQLBuilder()
        let filter = conditions(ParsedQuery(""), listing, &builder)
        let rows = try reader.rows(
            "SELECT d.source_app FROM doc d WHERE \(filter) AND d.source_app IS NOT NULL "
                + "GROUP BY d.source_app ORDER BY count(*) DESC, d.source_app LIMIT \(max(1, min(limit, 50)))",
            builder.bindings
        )
        return rows.compactMap { $0.first?.text }
    }

    /// A rebuild interrupted in an earlier run leaves the file mid-build until the
    /// consumer's next pass; that shows only in the file, not in `status`.
    private func indexState(_ reader: SearchIndexReader) throws -> SearchIndexState {
        let rows = try reader.rows("SELECT value FROM meta WHERE key = 'state'", [])
        return rows.first?.first == .text(IndexBuildState.building.rawValue) ? .rebuilding : status.state
    }

    private func browse(
        _ query: ParsedQuery, _ request: SearchRequest, _ reader: SearchIndexReader, _ state: SearchIndexState
    ) throws -> SearchPage {
        var counter = SQLBuilder()
        let countConditions = conditions(query, request, &counter)
        let total = try count(reader.rows("SELECT count(*) FROM doc d WHERE \(countConditions)", counter.bindings))
        var builder = SQLBuilder()
        let filter = conditions(query, request, &builder)
        let limit = builder.bind(.integer(Int64(request.limit)))
        let offset = builder.bind(.integer(Int64(request.offset)))
        let (usage, ordering) = Self.browseOrdering(request.order)
        let rows = try reader.rows("""
            SELECT d.id FROM doc d\(usage) WHERE \(filter)
            ORDER BY \(ordering) LIMIT \(limit) OFFSET \(offset)
            """, builder.bindings)
        let keys = try rows.map { row -> (id: Int64, tier: Int64) in
            guard case .integer(let id) = row[0] else { throw SearchIndexError.corrupt }
            return (id, Int64(SearchRelevance.allTermsAnywhere.rawValue))
        }
        return page(request, query, try results(for: keys, query: query, reader), total: total, complete: true,
                    state: state)
    }

    /// The join and `ORDER BY` of a browse. History activity accounts for recaptures after a use.
    private static func browseOrdering(_ order: SearchOrder) -> (join: String, orderBy: String) {
        switch order {
        case .lastCopied:
            return ("", "d.last_copied_at DESC, d.item_id, d.facet")
        case .lastUsed:
            return (" LEFT JOIN usage u ON u.item_id = d.item_id AND u.facet = d.facet",
                    "COALESCE(u.last_used_at, d.last_copied_at) DESC, d.last_copied_at DESC, d.item_id, d.facet")
        case .lastActivity:
            return (" LEFT JOIN usage u ON u.item_id = d.item_id AND u.facet = d.facet",
                    "CASE WHEN u.last_used_at > d.last_copied_at THEN u.last_used_at "
                        + "ELSE d.last_copied_at END DESC, d.item_id, d.facet")
        }
    }

    private func ranked(
        _ query: ParsedQuery, _ request: SearchRequest, _ reader: SearchIndexReader, _ state: SearchIndexState
    ) throws -> SearchPage {
        var counter = SQLBuilder()
        let countConditions = conditions(query, request, &counter)
        let total = try count(reader.rows("SELECT count(*) FROM doc d WHERE \(countConditions)", counter.bindings))
        var builder = SQLBuilder()
        let tier = relevance(query, &builder)
        let filter = conditions(query, request, &builder)
        let limit = builder.bind(.integer(Int64(request.limit)))
        let offset = builder.bind(.integer(Int64(request.offset)))
        let rows = try reader.rows("""
            SELECT d.id, \(tier) AS tier, COALESCE(u.use_count, 0) AS uses, COALESCE(u.last_used_at, 0) AS used
            FROM doc d LEFT JOIN usage u ON u.item_id = d.item_id AND u.facet = d.facet
            WHERE \(filter)
            ORDER BY tier, uses DESC, used DESC, d.last_copied_at DESC, d.item_id, d.facet
            LIMIT \(limit) OFFSET \(offset)
            """, builder.bindings)
        let keys = try rows.map { row -> (id: Int64, tier: Int64) in
            guard case .integer(let id) = row[0], case .integer(let tier) = row[1] else {
                throw SearchIndexError.corrupt
            }
            return (id, tier)
        }
        return page(request, query, try results(for: keys, query: query, reader), total: total, complete: true,
                    state: state)
    }

    /// Terms shorter than three scalars cannot use the trigram index, so every
    /// row is checked in id ranges. The first batch is published as soon as the
    /// first range is done; the final page is complete.
    private func scan(
        _ query: ParsedQuery, _ request: SearchRequest, _ reader: SearchIndexReader, _ state: SearchIndexState,
        _ cancellation: SearchCancellation, emit: (SearchPage) throws -> Void
    ) throws {
        guard case .integer(let maximum)? = try reader.rows("SELECT max(id) FROM doc", []).first?.first else {
            try emit(page(request, query, [], total: 0, complete: true, state: state))
            return
        }
        var keys: [RankKey] = []
        var lower: Int64 = 0
        var lastEmission: ContinuousClock.Instant?
        var lastWindow: [Int64] = []
        while lower < maximum {
            if cancellation.isCancelled { throw CancellationError() }
            let upper = min(maximum, lower + Int64(scanChunkSize))
            var builder = SQLBuilder()
            let tier = relevance(query, &builder)
            let filter = conditions(query, request, &builder)
            let low = builder.bind(.integer(lower))
            let high = builder.bind(.integer(upper))
            let rows = try reader.rows("""
                SELECT d.id, \(tier), COALESCE(u.use_count, 0), COALESCE(u.last_used_at, 0),
                       d.last_copied_at, d.item_id, d.facet
                FROM doc d LEFT JOIN usage u ON u.item_id = d.item_id AND u.facet = d.facet
                WHERE d.id > \(low) AND d.id <= \(high) AND \(filter)
                """, builder.bindings)
            keys += try rows.map(RankKey.init(row:))
            lower = upper
            onScanProgress?(upper)
            let complete = lower >= maximum
            let now = ContinuousClock.now
            guard complete || lastEmission.map({ now - $0 >= .milliseconds(100) }) ?? true else { continue }
            keys.sort(by: RankKey.precedes)
            let window = Array(keys.dropFirst(request.offset).prefix(request.limit))
            guard complete || lastEmission == nil || window.map(\.id) != lastWindow else { continue }
            let results = try results(for: window.map { (id: $0.id, tier: $0.tier) }, query: query, reader)
            try emit(page(request, query, results, total: keys.count, complete: complete, state: state))
            lastEmission = now
            lastWindow = window.map(\.id)
        }
    }

    private func page(
        _ request: SearchRequest, _ query: ParsedQuery, _ results: [SearchResult], total: Int, complete: Bool,
        state: SearchIndexState
    ) -> SearchPage {
        SearchPage(generation: request.generation, results: results, totalMatches: total, isComplete: complete,
                   indexState: state, queryWasTruncated: query.wasTruncated)
    }

    private func count(_ rows: [[SQLiteValue]]) throws -> Int {
        guard case .integer(let total)? = rows.first?.first else { throw SearchIndexError.corrupt }
        return Int(total)
    }

    /// Filters shared by counting, ranking and scanning. Every value is bound.
    private func conditions(_ query: ParsedQuery, _ request: SearchRequest, _ builder: inout SQLBuilder) -> String {
        var conditions: [String] = []
        switch request.collection == nil && !request.favoritesOnly ? request.scope : .memo {
        case .all: conditions.append("d.merged = 0")
        case .history: conditions.append("d.facet = 'history'")
        case .memo: conditions.append("d.facet = 'memo'")
        }
        switch request.collection {
        case .collection(let id)?:
            // Read from the collection's side, through its index, rather than tested row by row.
            conditions.append(
                "d.id IN (SELECT c.doc_id FROM doc_collection c "
                    + "WHERE c.collection_id = \(builder.bind(.text(id.rawValue.uuidString))))"
            )
        case .uncategorized?: conditions.append("NOT EXISTS (SELECT 1 FROM doc_collection c WHERE c.doc_id = d.id)")
        case nil: break
        }
        if request.favoritesOnly { conditions.append("d.is_favorite = 1") }
        if !request.kinds.isEmpty {
            let kinds = request.kinds.map(\.rawValue).sorted().map { builder.bind(.text($0)) }
            conditions.append("d.kind IN (\(kinds.joined(separator: ", ")))")
        }
        if let sourceApp = request.sourceApp {
            conditions.append("d.source_app = \(builder.bind(.text(sourceApp)))")
        }
        if let expression = query.ftsExpression {
            conditions.append("d.id IN (SELECT rowid FROM doc_fts WHERE doc_fts MATCH \(builder.bind(.text(expression))))")
        }
        for term in query.shortTerms {
            let value = builder.bind(.text(term))
            conditions.append(
                "(instr(d.n_title, \(value)) > 0 OR instr(d.n_body, \(value)) > 0 "
                    + "OR instr(d.n_url, \(value)) > 0 OR instr(d.n_note, \(value)) > 0)"
            )
        }
        return conditions.joined(separator: " AND ")
    }

    /// The tier of `SearchRelevance` for a matching row.
    private func relevance(_ query: ParsedQuery, _ builder: inout SQLBuilder) -> String {
        let phrase = builder.bind(.text(query.phrase))
        let titleHasAll = query.terms
            .map { "instr(d.n_title, \(builder.bind(.text($0)))) > 0" }
            .joined(separator: " AND ")
        // Byte lengths come first so trim() never copies a long body; a body with more
        // than 1 KiB of whitespace around the phrase is not an exact match.
        return """
            CASE
                WHEN d.n_title = \(phrase)
                     OR (octet_length(d.n_body) BETWEEN octet_length(\(phrase)) AND octet_length(\(phrase)) + 1024
                         AND trim(d.n_body, ' ' || char(9, 10, 13)) = \(phrase)) THEN 0
                WHEN substr(d.n_title, 1, length(\(phrase))) = \(phrase) THEN 1
                WHEN \(titleHasAll) THEN 2
                WHEN instr(d.n_title, \(phrase)) > 0 OR instr(d.n_body, \(phrase)) > 0
                     OR instr(d.n_url, \(phrase)) > 0 OR instr(d.n_note, \(phrase)) > 0 THEN 3
                ELSE 4
            END
            """
    }

    private func results(
        for keys: [(id: Int64, tier: Int64)], query: ParsedQuery, _ reader: SearchIndexReader
    ) throws -> [SearchResult] {
        guard !keys.isEmpty else { return [] }
        var builder = SQLBuilder()
        let terms = query.terms.map { builder.bind(.text($0)) }
        let hits = ["n_title", "n_body", "n_url", "n_note"].map { column in
            terms.isEmpty ? "0" : "(" + terms.map { "instr(d.\(column), \($0)) > 0" }.joined(separator: " OR ") + ")"
        }
        let longest = builder.bind(.text(query.terms.max { $0.unicodeScalars.count < $1.unicodeScalars.count } ?? ""))
        let ids = keys.map { builder.bind(.integer($0.id)) }.joined(separator: ", ")
        // The window starts near the first normalized match of the longest term;
        // length differences from folding are covered by the 200-character margin.
        let start = "max(1, instr(d.n_body, \(longest)) - 200)"
        let rows = try reader.rows("""
            SELECT d.id, d.item_id, d.facet, d.version, d.digest, d.saved_as_memo, d.has_explicit_memo_title,
                   d.kind, d.source_app,
                   d.last_copied_at, d.title, d.body_partial, d.is_favorite, \(hits.joined(separator: ", ")),
                   \(start), substr(d.body, \(start), 600), length(d.body), d.text_unavailable,
                   \(SQLiteSearchIndex.membershipColumn(document: "d")),
                   d.note, (SELECT u.last_used_at FROM usage u WHERE u.item_id = d.item_id AND u.facet = d.facet)
            FROM doc d WHERE d.id IN (\(ids))
            """, builder.bindings)
        var byID: [Int64: SearchResult] = [:]
        let tiers = Dictionary(keys.map { ($0.id, $0.tier) }, uniquingKeysWith: { first, _ in first })
        for row in rows {
            guard row.count == 24, case .integer(let id) = row[0], let itemID = row[1].uuid,
                  case .text(let facetText) = row[2], let facet = ContentFacet(rawValue: facetText),
                  let version = row[3].uuid, case .blob(let digest) = row[4],
                  case .integer(let savedAsMemo) = row[5], case .integer(let explicitMemoTitle) = row[6],
                  case .text(let kindText) = row[7], let kind = ContentKind(rawValue: kindText),
                  case .real(let copiedAt) = row[9], case .text(let title) = row[10],
                  case .integer(let partial) = row[11], case .integer(let favorite) = row[12],
                  case .integer(let windowStart) = row[17], case .text(let window) = row[18],
                  case .integer(let bodyLength) = row[19], case .integer(let unavailable) = row[20],
                  case .text(let note) = row[22] else {
                throw SearchIndexError.corrupt
            }
            let fields: [SearchMatchField] = [.title, .body, .url, .note]
            let matched = Set(zip(fields, row[13...16]).compactMap { field, value in
                value == .integer(1) ? field : nil
            })
            byID[id] = SearchResult(
                ref: ContentRef(itemID: ItemID(rawValue: itemID), facet: facet,
                                version: ContentVersion(rawValue: version), digest: digest),
                title: title,
                snippet: Self.snippet(window: window, windowStart: Int(windowStart), bodyLength: Int(bodyLength),
                                      terms: query.terms),
                matchedFields: matched,
                relevance: SearchRelevance(rawValue: Int(tiers[id] ?? 4)) ?? .allTermsAnywhere,
                kind: kind, sourceApp: row[8].text,
                lastCopiedAt: Date(timeIntervalSinceReferenceDate: copiedAt),
                savedAsMemo: savedAsMemo != 0, hasExplicitMemoTitle: explicitMemoTitle != 0,
                isFavorite: favorite != 0,
                collectionIDs: try SQLiteSearchIndex.collectionIDs(from: row[21]),
                isPartiallyIndexed: partial != 0,
                isTextUnavailable: unavailable != 0,
                note: note,
                lastUsedAt: row[23].number.map(Date.init(timeIntervalSinceReferenceDate:))
            )
        }
        return keys.compactMap { byID[$0.id] }
    }

    /// How a term is found in a snippet, and in a link's title on its card.
    static let snippetOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    /// Builds the display snippet from original text. `windowStart` and
    /// `bodyLength` are SQLite character positions in the stored body.
    static func snippet(window: String, windowStart: Int, bodyLength: Int, terms: [String]) -> SearchSnippet? {
        let match = terms.sorted { $0.unicodeScalars.count > $1.unicodeScalars.count }
            .lazy.compactMap { window.range(of: $0, options: snippetOptions) }.first
        guard let match else {
            // No term is in the window: show its first line. A window that starts
            // mid-body (folding moved the match) is marked so it never reads as the start.
            let line = window.split(whereSeparator: \.isNewline)
                .lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
            return line.map { SearchSnippet(text: (windowStart > 1 ? "…" : "") + $0.prefix(160), highlights: []) }
        }
        let start = window.index(match.lowerBound, offsetBy: -40, limitedBy: window.startIndex) ?? window.startIndex
        let end = window.index(start, offsetBy: 160, limitedBy: window.endIndex) ?? window.endIndex
        let leading = windowStart > 1 || start > window.startIndex
        let trailing = end < window.endIndex || windowStart - 1 + window.unicodeScalars.count < bodyLength
        let text = (leading ? "…" : "") + window[start..<end] + (trailing ? "…" : "")
        return SearchSnippet(text: text, highlights: highlights(in: text, terms: terms))
    }

    private static func highlights(in text: String, terms: [String]) -> [Range<Int>] {
        let string = text as NSString
        var ranges: [Range<Int>] = []
        for term in terms where !term.isEmpty {
            var searchRange = NSRange(location: 0, length: string.length)
            while true {
                let found = string.range(of: term, options: snippetOptions, range: searchRange)
                guard found.location != NSNotFound, found.length > 0 else { break }
                ranges.append(found.location..<(found.location + found.length))
                let next = found.location + found.length
                searchRange = NSRange(location: next, length: string.length - next)
            }
        }
        var merged: [Range<Int>] = []
        for range in ranges.sorted(by: { ($0.lowerBound, -$0.count) < ($1.lowerBound, -$1.count) })
        where merged.last.map({ range.lowerBound >= $0.upperBound }) ?? true {
            merged.append(range)
        }
        return merged
    }
}

/// Builds numbered SQL parameters (`?1`, `?2`, …) so one value can be reused.
private struct SQLBuilder {
    private(set) var bindings: [SQLiteValue] = []

    mutating func bind(_ value: SQLiteValue) -> String {
        bindings.append(value)
        return "?\(bindings.count)"
    }
}

/// The ranking key; must order exactly like the SQL `ORDER BY` in `ranked`.
private struct RankKey {
    let id: Int64
    let tier: Int64
    let uses: Int64
    let lastUsed: Double
    let lastCopied: Double
    let itemID: String
    let facet: String

    init(row: [SQLiteValue]) throws {
        guard row.count == 7, case .integer(let id) = row[0], case .integer(let tier) = row[1],
              case .integer(let uses) = row[2], let lastUsed = row[3].number, let lastCopied = row[4].number,
              case .text(let itemID) = row[5], case .text(let facet) = row[6] else {
            throw SearchIndexError.corrupt
        }
        self.id = id
        self.tier = tier
        self.uses = uses
        self.lastUsed = lastUsed
        self.lastCopied = lastCopied
        self.itemID = itemID
        self.facet = facet
    }

    static func precedes(_ lhs: RankKey, _ rhs: RankKey) -> Bool {
        if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
        if lhs.uses != rhs.uses { return lhs.uses > rhs.uses }
        if lhs.lastUsed != rhs.lastUsed { return lhs.lastUsed > rhs.lastUsed }
        if lhs.lastCopied != rhs.lastCopied { return lhs.lastCopied > rhs.lastCopied }
        if lhs.itemID != rhs.itemID { return lhs.itemID < rhs.itemID }
        return lhs.facet < rhs.facet
    }
}

private extension SQLiteValue {
    var number: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .real(let value): value
        default: nil
        }
    }
}

/// Cancels one search from any thread: marks it and interrupts its reader.
private final class SearchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var reader: SearchIndexReader?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        lock.withLock {
            cancelled = true
            reader?.interrupt()
        }
    }

    /// Returns false when the search was cancelled before its reader opened.
    func attach(_ reader: SearchIndexReader) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            self.reader = reader
            return true
        }
    }

    func detach() {
        lock.withLock { reader = nil }
    }
}
