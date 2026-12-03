import Foundation

struct LibraryService: Sendable {
    let controller: PersistenceController

    /// Gives a clip its memo facet, placed in `collectionIDs` and marked a favorite when asked, in one
    /// transaction. A clip that already has a memo is returned as it is, whatever was asked for it.
    func saveAsMemo(
        _ itemID: ItemID, collectionIDs: [CollectionID] = [], isFavorite: Bool = false,
        expecting expectedIdentity: StoreIdentity? = nil
    ) async throws -> SaveMemoOutcome {
        let identity = try await operationIdentity(expectedIdentity)
        let repository = ContentRepository(controller: controller)
        let itemState = try await repository.recordState(.item(itemID))
        guard case .item(var item) = itemState.value, item.deletedAt == nil else {
            throw StoreError.staleReference
        }
        if item.memoID != nil {
            let existing = try await currentMemoState(itemID: itemID).ref
            try await validateIdentity(identity)
            return .existing(existing)
        }

        let historyRef = try await currentHistoryRef(item: item, repository: repository)
        let content = try await repository.read(historyRef)
        guard content.integrity == .complete else { throw StoreError.staleReference }
        let extracted = try MemoTextExtractor.editableText(from: content)
        let displayKind: MemoKind = extracted.map {
            ContentKind.isMarkdown($0.sourceRepresentationType) ? .markdown : .plainText
        } ?? .plainText
        let memo = MemoValue(
            itemID: itemID, bodyMode: .inheritedCapture,
            sourceRepresentationType: extracted?.sourceRepresentationType,
            displayKind: displayKind.rawValue
        )
        item.memoID = memo.id
        item.collectionIDs = collectionIDs
        item.isFavorite = isFavorite
        var preconditions: [StorePrecondition] = [
            .recordUnchanged(.item(itemID), fingerprint: itemState.fingerprint),
            .contentVersion(historyRef),
            .facetVisible(itemID, .memo, false),
        ]
        preconditions += activeCollectionPreconditions(item.collectionIDs)
        do {
            _ = try await writer.commit(StoreTransaction(
                identity: identity,
                preconditions: preconditions,
                mutations: [.insert(.memo(memo)), .update(.item(item))]
            ))
            return .created(ContentRef(
                itemID: itemID, facet: .memo,
                version: historyRef.version, digest: historyRef.digest
            ))
        } catch StoreError.preconditionFailed {
            do {
                let existing = try await currentMemoState(itemID: itemID).ref
                try await validateIdentity(identity)
                return .existing(existing)
            } catch {
                try await validateIdentity(identity)
                throw StoreError.preconditionFailed
            }
        }
    }

    func create(
        _ draft: MemoDraft, expecting expectedIdentity: StoreIdentity? = nil
    ) async throws -> ContentRef {
        let identity = try await operationIdentity(expectedIdentity)
        guard !isBlank(draft.title) || !isBlank(draft.body) || !isBlank(draft.note) else {
            throw LibraryServiceError.invalidDraft
        }
        if let existing = try await retryEquivalentRef(for: draft, identity: identity) { return existing }
        let body = Data(draft.body.utf8)
        let version = ContentVersion()
        let digest = ContentDigest.sha256(body)
        let memo = MemoValue(
            itemID: draft.itemID, title: draft.title, bodyMode: draft.kind.bodyMode,
            body: body, version: version, digest: digest, languageHint: draft.languageHint,
            note: draft.note, displayKind: draft.kind.rawValue
        )
        let item = ItemValue(id: draft.itemID, memoID: memo.id, collectionIDs: draft.collectionIDs)
        var preconditions: [StorePrecondition] = [
            .absent(.item(draft.itemID)),
            .absent(.memo(memo.id)),
        ]
        preconditions += activeCollectionPreconditions(item.collectionIDs)
        do {
            _ = try await writer.commit(StoreTransaction(
                identity: identity,
                preconditions: preconditions,
                mutations: [.insert(.memo(memo)), .insert(.item(item))]
            ))
            return ContentRef(itemID: draft.itemID, facet: .memo, version: version, digest: digest)
        } catch StoreError.preconditionFailed {
            if let existing = try await retryEquivalentRef(for: draft, identity: identity) { return existing }
            try await validateIdentity(identity)
            throw StoreError.preconditionFailed
        }
    }

    func commit(
        _ edit: MemoEdit, base: ContentRef, expecting expectedIdentity: StoreIdentity? = nil
    ) async throws -> CommitOutcome {
        let identity = try await operationIdentity(expectedIdentity)
        guard base.facet == .memo else { throw StoreError.staleReference }
        let state = try await currentMemoState(itemID: base.itemID)
        if state.memoFingerprint != edit.expectedMemoFingerprint {
            if try await alreadyReflects(edit, state: state) {
                try await validateIdentity(identity)
                return .updated(state.ref)
            }
            return try await conflictCopy(edit, state: state, identity: identity)
        }
        guard state.ref == base else { throw StoreError.staleReference }

        var updated = state.memo
        updated.title = edit.title
        updated.languageHint = edit.languageHint
        updated.note = edit.note
        if let bodyText = edit.body {
            if state.memo.bodyMode == .inheritedCapture {
                guard try MemoTextExtractor.editableText(from: state.content) != nil else {
                    throw LibraryServiceError.contentNotEditable
                }
            }
            let kind = edit.kind ?? kind(for: state.memo)
            let bytes = Data(bodyText.utf8)
            let bodyChanged = state.memo.bodyMode == .inheritedCapture
                || state.memo.bodyMode != kind.bodyMode
                || state.memo.body != bytes
            updated.bodyMode = kind.bodyMode
            updated.body = bytes
            updated.digest = ContentDigest.sha256(bytes)
            updated.displayKind = kind.rawValue
            if bodyChanged { updated.version = ContentVersion() }
        } else if let kind = edit.kind {
            let currentKind = self.kind(for: state.memo)
            let needsOwnedBody = kind != currentKind
                && (state.memo.bodyMode == .inheritedCapture || state.memo.bodyMode != kind.bodyMode)
            if needsOwnedBody {
                let source: String
                switch state.memo.bodyMode {
                case .inheritedCapture:
                    guard let extracted = try MemoTextExtractor.editableText(from: state.content) else {
                        throw LibraryServiceError.contentNotEditable
                    }
                    source = extracted.text
                case .ownedPlainText, .ownedMarkdown:
                    guard let body = state.memo.body, let decoded = String(data: body, encoding: .utf8) else {
                        throw StoreError.corruptStore
                    }
                    source = decoded
                }
                let bytes = Data(source.utf8)
                updated.bodyMode = kind.bodyMode
                updated.body = bytes
                updated.version = ContentVersion()
                updated.digest = ContentDigest.sha256(bytes)
                updated.sourceRepresentationType = nil
            }
            updated.displayKind = kind.rawValue
        }

        guard updated != state.memo else {
            try await validateIdentity(identity)
            return .unchanged(state.ref)
        }
        let resultRef = try await ref(
            for: updated, item: state.item, repository: ContentRepository(controller: controller)
        )
        do {
            _ = try await writer.commit(StoreTransaction(
                identity: identity,
                preconditions: [
                    .recordUnchanged(.memo(state.memo.id), fingerprint: state.memoFingerprint),
                    .contentVersion(state.ref),
                ],
                mutations: [.update(.memo(updated))]
            ))
            return .updated(resultRef)
        } catch StoreError.preconditionFailed {
            try await validateIdentity(identity)
            let latest = try await currentMemoState(itemID: base.itemID)
            if try await alreadyReflects(edit, state: latest) {
                try await validateIdentity(identity)
                return .updated(latest.ref)
            }
            guard latest.memoFingerprint != edit.expectedMemoFingerprint else {
                throw StoreError.preconditionFailed
            }
            return try await conflictCopy(edit, state: latest, identity: identity)
        }
    }

    func duplicate(
        _ ref: ContentRef,
        stableItemID: ItemID = ItemID(),
        expecting expectedIdentity: StoreIdentity? = nil
    ) async throws -> ContentRef {
        let identity = try await operationIdentity(expectedIdentity)
        guard ref.facet == .memo else { throw StoreError.staleReference }
        let state = try await currentMemoState(itemID: ref.itemID)
        guard state.ref == ref else { throw StoreError.staleReference }
        if state.memo.bodyMode == .inheritedCapture {
            return try await inheritedCopy(
                itemID: stableItemID, title: state.memo.title,
                displayKind: state.memo.displayKind, languageHint: state.memo.languageHint,
                note: state.memo.note, source: state, identity: identity
            )
        }
        let snapshot = try editingSnapshot(state)
        guard let body = snapshot.body else { throw LibraryServiceError.contentNotEditable }
        return try await create(MemoDraft(
            itemID: stableItemID, title: snapshot.title, body: body, kind: snapshot.kind,
            languageHint: snapshot.languageHint, note: snapshot.note
        ), expecting: identity)
    }

    func editingSnapshot(_ ref: ContentRef) async throws -> MemoEditingSnapshot {
        guard ref.facet == .memo else { throw StoreError.staleReference }
        let state = try await currentMemoState(itemID: ref.itemID)
        guard state.ref == ref else { throw StoreError.staleReference }
        return try editingSnapshot(state)
    }

    /// Reads one explicit prompt template as a consistent memo snapshot. A normal snippet is not a template.
    func readTemplate(
        _ ref: ContentRef, expecting identity: StoreIdentity, memoFingerprint: Data? = nil
    ) async throws -> PromptTemplateSnapshot? {
        guard ref.facet == .memo else { throw StoreError.staleReference }
        _ = try await operationIdentity(identity)
        let read: AtomicTemplateRead
        do {
            read = try await controller.perform { context in
                let record = try StoredRecords.atomicOwnedMemo(itemID: ref.itemID, in: context)
                let item = record.item
                let memo = record.memo
                guard memo.displayKind == MemoKind.promptTemplate.rawValue else {
                    return AtomicTemplateRead.notTemplate
                }
                guard memo.bodyMode == .ownedPlainText, let bytes = memo.body,
                      let version = memo.version, let digest = memo.digest,
                      digest == ContentDigest.sha256(bytes),
                      let source = String(data: bytes, encoding: .utf8) else {
                    throw StoreError.corruptStore
                }
                let currentRef = ContentRef(itemID: item.id, facet: .memo, version: version, digest: digest)
                guard currentRef == ref else { throw StoreError.staleReference }
                let title = memo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? item.title
                    : memo.title
                return AtomicTemplateRead(title: title, source: source, fingerprint: record.fingerprint)
            }
        } catch StoreError.notFound {
            throw StoreError.staleReference
        }
        try await validateIdentity(identity)
        guard let source = read.source, let fingerprint = read.fingerprint else { return nil }
        if let memoFingerprint, memoFingerprint != fingerprint { throw StoreError.staleReference }
        let template = try PromptTemplate(source: source)
        return PromptTemplateSnapshot(
            ref: ref, storeIdentity: identity, memoFingerprint: fingerprint,
            title: read.title ?? "", source: source, template: template,
            syntaxVersion: PromptTemplate.syntaxVersion
        )
    }

    private var writer: WriteCoordinator { WriteCoordinator(controller: controller) }

    private func currentHistoryRef(item: ItemValue, repository: ContentRepository) async throws -> ContentRef {
        guard item.historyEligible, item.historyDeletedAt == nil, let captureID = item.captureID else {
            throw StoreError.staleReference
        }
        return try await captureRef(
            itemID: item.id, captureID: captureID, facet: .history, repository: repository
        )
    }

    private func captureRef(
        itemID: ItemID, captureID: UUID, facet: ContentFacet, repository: ContentRepository
    ) async throws -> ContentRef {
        let captureState = try await repository.recordState(.capture(captureID))
        guard case .capture(let capture) = captureState.value else { throw StoreError.corruptStore }
        return ContentRef(
            itemID: itemID, facet: facet, version: ContentVersion(rawValue: captureID), digest: capture.digest
        )
    }

    private func currentMemoState(itemID: ItemID) async throws -> CurrentMemoState {
        let repository = ContentRepository(controller: controller)
        do {
            let itemState = try await repository.recordState(.item(itemID))
            guard case .item(let item) = itemState.value,
                  item.deletedAt == nil, let memoID = item.memoID else {
                throw StoreError.staleReference
            }
            let memoState = try await repository.recordState(.memo(memoID))
            guard case .memo(let memo) = memoState.value,
                  memo.itemID == itemID, memo.deletedAt == nil else {
                throw StoreError.staleReference
            }
            let currentRef = try await ref(for: memo, item: item, repository: repository)
            let content = try await repository.read(currentRef)
            guard content.integrity == .complete else { throw StoreError.staleReference }
            return CurrentMemoState(
                item: item, memo: memo, memoFingerprint: memoState.fingerprint,
                ref: currentRef, content: content
            )
        } catch StoreError.notFound {
            throw StoreError.staleReference
        }
    }

    private func ref(
        for memo: MemoValue, item: ItemValue, repository: ContentRepository
    ) async throws -> ContentRef {
        switch memo.bodyMode {
        case .inheritedCapture:
            guard let captureID = item.captureID else { throw StoreError.corruptStore }
            return try await captureRef(
                itemID: item.id, captureID: captureID, facet: .memo, repository: repository
            )
        case .ownedPlainText, .ownedMarkdown:
            guard let version = memo.version, let digest = memo.digest else { throw StoreError.corruptStore }
            return ContentRef(itemID: item.id, facet: .memo, version: version, digest: digest)
        }
    }

    private func editingSnapshot(_ state: CurrentMemoState) throws -> MemoEditingSnapshot {
        let body: String?
        switch state.memo.bodyMode {
        case .inheritedCapture:
            body = try MemoTextExtractor.editableText(from: state.content)?.text
        case .ownedPlainText, .ownedMarkdown:
            guard let bytes = state.memo.body, let decoded = String(data: bytes, encoding: .utf8) else {
                throw StoreError.corruptStore
            }
            body = decoded
        }
        return MemoEditingSnapshot(
            ref: state.ref, itemID: state.item.id, memoID: state.memo.id,
            title: state.memo.title, body: body, bodyMode: state.memo.bodyMode,
            kind: kind(for: state.memo), languageHint: state.memo.languageHint,
            note: state.memo.note, memoFingerprint: state.memoFingerprint
        )
    }

    private func kind(for memo: MemoValue) -> MemoKind {
        if let raw = memo.displayKind, let kind = MemoKind(rawValue: raw) { return kind }
        if memo.bodyMode == .ownedMarkdown { return .markdown }
        if memo.languageHint != nil { return .code }
        return .plainText
    }

    private func conflictCopy(
        _ edit: MemoEdit, state: CurrentMemoState, identity: StoreIdentity
    ) async throws -> CommitOutcome {
        let changesKind = edit.kind.map { $0 != kind(for: state.memo) } == true
        if edit.body == nil, state.memo.bodyMode == .inheritedCapture, !changesKind {
            return .conflictCopy(try await inheritedCopy(
                itemID: edit.conflictItemID, title: edit.title,
                displayKind: edit.kind?.rawValue ?? state.memo.displayKind,
                languageHint: edit.languageHint, note: edit.note, source: state, identity: identity
            ))
        }
        if edit.body != nil, state.memo.bodyMode == .inheritedCapture,
           try MemoTextExtractor.editableText(from: state.content) == nil {
            throw LibraryServiceError.contentNotEditable
        }
        let snapshot = try editingSnapshot(state)
        guard let body = edit.body ?? snapshot.body else { throw LibraryServiceError.contentNotEditable }
        return .conflictCopy(try await create(MemoDraft(
            itemID: edit.conflictItemID, title: edit.title, body: body,
            kind: edit.kind ?? snapshot.kind, languageHint: edit.languageHint, note: edit.note,
            collectionIDs: state.item.collectionIDs
        ), expecting: identity))
    }

    private func inheritedCopy(
        itemID: ItemID,
        title: String,
        displayKind: String?,
        languageHint: String?,
        note: String,
        source: CurrentMemoState,
        identity: StoreIdentity
    ) async throws -> ContentRef {
        guard let captureID = source.item.captureID else { throw StoreError.corruptStore }
        if let existing = try await retryEquivalentInheritedRef(
            itemID: itemID, captureID: captureID, title: title,
            displayKind: displayKind, sourceRepresentationType: source.memo.sourceRepresentationType,
            languageHint: languageHint, note: note, collectionIDs: source.item.collectionIDs,
            identity: identity
        ) {
            return existing
        }

        let memo = MemoValue(
            itemID: itemID, title: title, bodyMode: .inheritedCapture,
            sourceRepresentationType: source.memo.sourceRepresentationType,
            languageHint: languageHint, note: note, displayKind: displayKind
        )
        let item = ItemValue(
            id: itemID, captureID: captureID, memoID: memo.id,
            collectionIDs: source.item.collectionIDs
        )
        var preconditions: [StorePrecondition] = [
            .contentVersion(source.ref),
            .recordUnchanged(.memo(source.memo.id), fingerprint: source.memoFingerprint),
            .exists(.capture(captureID)),
            .absent(.item(itemID)),
            .absent(.memo(memo.id)),
        ]
        preconditions += activeCollectionPreconditions(item.collectionIDs)
        do {
            _ = try await writer.commit(StoreTransaction(
                identity: identity,
                preconditions: preconditions,
                mutations: [.insert(.memo(memo)), .insert(.item(item))]
            ))
            return try await ref(
                for: memo, item: item, repository: ContentRepository(controller: controller)
            )
        } catch StoreError.preconditionFailed {
            if let existing = try await retryEquivalentInheritedRef(
                itemID: itemID, captureID: captureID, title: title,
                displayKind: displayKind, sourceRepresentationType: source.memo.sourceRepresentationType,
                languageHint: languageHint, note: note, collectionIDs: source.item.collectionIDs,
                identity: identity
            ) {
                return existing
            }
            try await validateIdentity(identity)
            throw StoreError.preconditionFailed
        }
    }

    private func retryEquivalentInheritedRef(
        itemID: ItemID,
        captureID: UUID,
        title: String,
        displayKind: String?,
        sourceRepresentationType: String?,
        languageHint: String?,
        note: String,
        collectionIDs: [CollectionID],
        identity: StoreIdentity
    ) async throws -> ContentRef? {
        let repository = ContentRepository(controller: controller)
        let itemState: RecordState
        do {
            itemState = try await repository.recordState(.item(itemID))
        } catch StoreError.notFound {
            return nil
        }
        guard case .item(let item) = itemState.value,
              item.deletedAt == nil, item.captureID == captureID,
              !item.historyEligible, item.historyDeletedAt == nil,
              item.collectionIDs == CollectionID.sorted(collectionIDs),
              let memoID = item.memoID else {
            try await validateIdentity(identity)
            throw LibraryServiceError.stableIdentityCollision
        }
        let memoState: RecordState
        do {
            memoState = try await repository.recordState(.memo(memoID))
        } catch StoreError.notFound {
            try await validateIdentity(identity)
            throw LibraryServiceError.stableIdentityCollision
        }
        guard case .memo(let memo) = memoState.value,
              memo.itemID == itemID, memo.deletedAt == nil,
              memo.title == title, memo.bodyMode == .inheritedCapture,
              memo.sourceRepresentationType == sourceRepresentationType,
              memo.body == nil, memo.version == nil, memo.digest == nil,
              memo.languageHint == languageHint, memo.displayKind == displayKind,
              memo.note == note else {
            try await validateIdentity(identity)
            throw LibraryServiceError.stableIdentityCollision
        }
        let currentRef = try await ref(for: memo, item: item, repository: repository)
        let content = try await repository.read(currentRef)
        guard content.integrity == .complete else { throw StoreError.staleReference }
        try await validateIdentity(identity)
        return currentRef
    }

    private func alreadyReflects(_ edit: MemoEdit, state: CurrentMemoState) async throws -> Bool {
        guard state.memo.title == edit.title,
              state.memo.languageHint == edit.languageHint,
              state.memo.note == edit.note else { return false }
        if let kind = edit.kind, state.memo.displayKind != kind.rawValue { return false }
        guard let body = edit.body else { return true }
        let expectedKind = edit.kind ?? kind(for: state.memo)
        return state.memo.bodyMode == expectedKind.bodyMode && state.memo.body == Data(body.utf8)
    }

    private func retryEquivalentRef(
        for draft: MemoDraft, identity: StoreIdentity
    ) async throws -> ContentRef? {
        let repository = ContentRepository(controller: controller)
        let itemState: RecordState
        do {
            itemState = try await repository.recordState(.item(draft.itemID))
        } catch StoreError.notFound {
            return nil
        }
        guard case .item(let item) = itemState.value,
              item.deletedAt == nil, item.captureID == nil, !item.historyEligible,
              item.historyDeletedAt == nil, item.collectionIDs == CollectionID.sorted(draft.collectionIDs),
              let memoID = item.memoID else {
            try await validateIdentity(identity)
            throw LibraryServiceError.stableIdentityCollision
        }
        let memoState: RecordState
        do {
            memoState = try await repository.recordState(.memo(memoID))
        } catch StoreError.notFound {
            try await validateIdentity(identity)
            throw LibraryServiceError.stableIdentityCollision
        }
        let bytes = Data(draft.body.utf8)
        guard case .memo(let memo) = memoState.value,
              memo.itemID == draft.itemID, memo.deletedAt == nil,
              memo.title == draft.title, memo.bodyMode == draft.kind.bodyMode,
              memo.body == bytes, memo.digest == ContentDigest.sha256(bytes),
              memo.languageHint == draft.languageHint, memo.displayKind == draft.kind.rawValue,
              memo.note == draft.note else {
            try await validateIdentity(identity)
            throw LibraryServiceError.stableIdentityCollision
        }
        let currentRef = try await ref(for: memo, item: item, repository: repository)
        try await validateIdentity(identity)
        return currentRef
    }

    private func activeCollectionPreconditions(_ collectionIDs: [CollectionID]) -> [StorePrecondition] {
        collectionIDs.map(StorePrecondition.collectionActive)
    }

    private func operationIdentity(_ expected: StoreIdentity?) async throws -> StoreIdentity {
        let current = try await controller.identity()
        guard expected == nil || expected == current else { throw StoreError.preconditionFailed }
        return expected ?? current
    }

    private func validateIdentity(_ expected: StoreIdentity) async throws {
        guard try await controller.identity() == expected else { throw StoreError.preconditionFailed }
    }

    private func isBlank(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct AtomicTemplateRead: Sendable {
    static let notTemplate = AtomicTemplateRead(title: nil, source: nil, fingerprint: nil)
    let title: String?
    let source: String?
    let fingerprint: Data?
}

private struct CurrentMemoState: Sendable {
    let item: ItemValue
    let memo: MemoValue
    let memoFingerprint: Data
    let ref: ContentRef
    let content: ResolvedContent
}
