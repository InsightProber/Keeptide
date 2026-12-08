import CoreData
import Foundation

struct RecordState: Sendable {
    let value: RecordValue
    let fingerprint: Data
}

struct CollectionMembershipSnapshot: Sendable {
    let members: [RecordState]
    let fingerprint: Data
}

struct RecentActivitySummary: Equatable, Sendable {
    let item: ItemSummary
    let date: Date
}

struct ContentRepository: Sendable {
    let controller: PersistenceController

    func read(_ ref: ContentRef) async throws -> ResolvedContent {
        let cancellation = ContentReadCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await controller.perform { context in
                try cancellation.check()
                context.reset()
                defer { context.reset() }
                let content = try StoredRecords.resolve(ref, in: context)
                try cancellation.check()
                return content
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func recent(limit: Int) async throws -> [ItemSummary] {
        guard (0...1000).contains(limit) else { throw StoreError.invalidTransaction }
        let textLinksSince = controller.textLinksSince
        return try await controller.perform { context in
            context.reset()
            return try StoredRecords.summaries(limit: limit, textLinksSince: textLinksSince, in: context)
        }
    }

    /// Current history ordered by the later of its last capture and its last successful local copy or paste. Both
    /// stores are read in one context snapshot. Memo-only items and stale usage rows do not consume the limit.
    func recentActivity(limit: Int) async throws -> [RecentActivitySummary] {
        guard (0...1000).contains(limit) else { throw StoreError.invalidTransaction }
        guard limit > 0 else { return [] }
        let textLinksSince = controller.textLinksSince
        return try await controller.perform { context in
            context.reset()
            let copied = try StoredRecords.historySummaries(limit: limit, textLinksSince: textLinksSince, in: context)
            let copiedCutoff = copied.count == limit ? copied.last?.lastCopiedAt : nil
            var validItemsByID = Dictionary(uniqueKeysWithValues: copied.map { ($0.itemID, $0) })
            let request = NSFetchRequest<NSDictionary>(entityName: "UsageSummary")
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["itemID", "lastUsedAt"]
            request.predicate = copiedCutoff.map {
                NSPredicate(format: "facet == %@ AND lastUsedAt >= %@",
                            ContentFacet.history.rawValue, $0 as NSDate)
            } ?? NSPredicate(format: "facet == %@", ContentFacet.history.rawValue)
            request.sortDescriptors = [
                NSSortDescriptor(key: "lastUsedAt", ascending: false),
                NSSortDescriptor(key: "itemID", ascending: true)
            ]
            request.fetchLimit = 128
            var usesByID: [ItemID: Date] = [:]
            while usesByID.count < limit {
                let rows = try context.fetch(request)
                var pageUses: [(itemID: ItemID, usedAt: Date)] = []
                for row in rows {
                    guard let rawID = row["itemID"] as? UUID,
                          let usedAt = row["lastUsedAt"] as? Date,
                          usedAt.timeIntervalSinceReferenceDate.isFinite else { continue }
                    pageUses.append((ItemID(rawValue: rawID), usedAt))
                }
                let unknownIDs = pageUses.map(\.itemID).filter { validItemsByID[$0] == nil }
                for item in try StoredRecords.summaries(itemIDs: unknownIDs, textLinksSince: textLinksSince, in: context) where item.history != nil {
                    validItemsByID[item.itemID] = item
                }
                for (itemID, usedAt) in pageUses {
                    guard validItemsByID[itemID] != nil else { continue }
                    usesByID[itemID] = max(usesByID[itemID] ?? .distantPast, usedAt)
                }
                guard rows.count == request.fetchLimit else { break }
                request.fetchOffset += rows.count
            }

            var ranked = validItemsByID.values.map { item in
                RecentActivitySummary(item: item, date: max(item.lastCopiedAt, usesByID[item.itemID] ?? item.lastCopiedAt))
            }
            ranked.sort {
                if $0.date != $1.date { return $0.date > $1.date }
                return $0.item.itemID.rawValue.uuidString < $1.item.itemID.rawValue.uuidString
            }
            return Array(ranked.prefix(limit))
        }
    }

    /// The items asked for, in the order asked and each once. Unknown and deleted items, and items with neither a
    /// history nor a memo facet to show, are left out.
    func summaries(for itemIDs: [ItemID]) async throws -> [ItemSummary] {
        let textLinksSince = controller.textLinksSince
        return try await controller.perform { context in
            context.reset()
            return try StoredRecords.summaries(itemIDs: itemIDs, textLinksSince: textLinksSince, in: context)
        }
    }

    /// The item's current ref for `facet`; nil, or a throw, when it has none.
    func currentRef(itemID: ItemID, facet: ContentFacet) async throws -> ContentRef? {
        try await controller.perform { context in
            context.reset()
            defer { context.reset() }
            return try StoredRecords.currentRef(itemID: itemID, facet: facet, in: context)
        }
    }

    func recordState(_ key: RecordKey) async throws -> RecordState {
        try await controller.perform { context in
            context.reset()
            defer { context.reset() }
            guard let value = try StoredRecords.value(key, in: context) else { throw StoreError.notFound }
            return RecordState(value: value, fingerprint: try StoredRecords.fingerprint(key, in: context))
        }
    }

    func candidateFingerprint(digest: Data) async throws -> Data {
        try await controller.perform { context in
            context.reset()
            return try StoredRecords.candidateFingerprint(digest: digest, in: context)
        }
    }

    func referenceFingerprint(snapshotID: UUID) async throws -> Data {
        try await controller.perform { context in
            context.reset()
            return try StoredRecords.referenceFingerprint(snapshotID: snapshotID, in: context)
        }
    }

    func collectionMembershipFingerprint(_ collectionID: CollectionID) async throws -> Data {
        try await controller.perform { context in
            context.reset()
            defer { context.reset() }
            return try StoredRecords.collectionMembershipFingerprint(collectionID, in: context)
        }
    }

    func collectionMembershipSnapshot(_ collectionID: CollectionID) async throws -> CollectionMembershipSnapshot {
        try await controller.perform { context in
            context.reset()
            defer { context.reset() }
            let ids = try StoredRecords.collectionMemberIDs(collectionID, in: context)
            let members = try ids.map { id -> RecordState in
                let key = RecordKey.item(id)
                guard let value = try StoredRecords.value(key, in: context) else { throw StoreError.corruptStore }
                return RecordState(value: value, fingerprint: try StoredRecords.fingerprint(key, in: context))
            }
            return CollectionMembershipSnapshot(
                members: members,
                fingerprint: try StoredRecords.canonicalDigest(ids.map { $0.rawValue.uuidString })
            )
        }
    }
}

private final class ContentReadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false

    func cancel() {
        lock.withLock { isCancelled = true }
    }

    func check() throws {
        if lock.withLock({ isCancelled }) {
            throw CancellationError()
        }
    }
}
