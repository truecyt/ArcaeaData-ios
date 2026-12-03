import ArcaeaCore
import Foundation

actor OcrBatchSession {
    private let batches: OcrBatchStore
    private let scores: ScoreStore

    init(root: URL, databaseURL: URL) throws {
        batches = try OcrBatchStore(root: root)
        scores = try ScoreStore(databaseURL: databaseURL)
    }

    func load() throws -> OcrBatch? {
        _ = try batches.load()
        _ = try batches.reconcileReceipt(scoreStore: scores)
        return try batches.load()
    }

    func append(data: Data, name: String) throws -> OcrBatch {
        if let batch = try batches.load() {
            if batch.status == .saved || batch.status == .cancelled { try batches.create() }
        } else {
            try batches.create()
        }
        return try batches.append(data: data, suggestedName: name)
    }

    func append(file: URL, name: String? = nil) throws -> OcrBatch {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        return try append(data: OcrBoundedFile.read(file, maximumBytes: OcrImageNormalizer.maxBytes),
                          name: name ?? file.lastPathComponent)
    }

    func save(_ item: OcrBatchItem) throws -> OcrBatch { try batches.saveItem(item) }
    func save(_ item: OcrBatchItem, replacing expected: OcrBatchItem, batchID: UUID) throws -> OcrBatch {
        guard let batch = try batches.load(), batch.id == batchID, item.id == expected.id,
              batch.items.contains(expected) else { throw OcrBatchStore.Failure.invalidItem }
        return try batches.saveItem(item)
    }
    func select(batchID: UUID, itemID: UUID, selected: Bool, record: ScoreRecord? = nil, expecting item: OcrBatchItem? = nil) throws -> OcrBatch {
        if let item, try batches.load()?.items.contains(item) != true { throw OcrBatchStore.Failure.invalidItem }
        return try batches.select(batchID: batchID, itemID: itemID, selected: selected, record: record)
    }
    func running(_ value: Bool) throws -> OcrBatch { try batches.setRunning(value) }
    func retry(_ id: UUID) throws -> OcrBatch { try batches.retry(itemID: id) }
    func skip(_ id: UUID) throws -> OcrBatch { try batches.skip(itemID: id) }
    func remove(_ id: UUID) throws -> OcrBatch { try batches.remove(itemID: id) }
    func cancel() throws -> OcrBatch { try batches.cancel() }
    func resumeReview() throws -> OcrBatch { try batches.resumeReview(scoreStore: scores) }
    func image(_ id: UUID) throws -> OcrImportedImage { try batches.importedImage(itemID: id) }
    func restore(_ id: UUID, file: URL) throws -> OcrBatch {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        return try batches.restoreImage(itemID: id, data: OcrBoundedFile.read(file, maximumBytes: OcrImageNormalizer.maxBytes))
    }

    func confirm(songs: [Song]) throws -> OcrBatch {
        guard let batch = try batches.load() else { throw OcrBatchStore.Failure.noActiveBatch }
        if batch.status == .saved { return batch }
        return try commit(batch.submission ?? batches.freezeConfirmation(), songs: songs)
    }

    func confirm(batchID: UUID, itemIDs: Set<UUID>, songs: [Song], expecting items: [OcrBatchItem]? = nil) throws -> OcrBatch {
        guard let batch = try batches.load(), batch.id == batchID, !itemIDs.isEmpty else { throw OcrBatchStore.Failure.invalidItem }
        let requested = batch.items.filter { itemIDs.contains($0.id) }
        guard requested.count == itemIDs.count else { throw OcrBatchStore.Failure.invalidItem }
        if requested.allSatisfy({ $0.status == .saved }) { return batch }
        if let items, !items.allSatisfy(batch.items.contains) { throw OcrBatchStore.Failure.invalidItem }
        if let frozen = batch.submission {
            let frozenIDs = frozen.itemIDs ?? batch.items.filter { $0.status == .confirmed }.map(\.id)
            guard Set(frozenIDs) == itemIDs else { throw OcrBatchStore.Failure.invalidItem }
            return try commit(frozen, songs: songs)
        }
        return try commit(batches.freezeConfirmation(batchID: batchID, itemIDs: itemIDs), songs: songs)
    }

    private func commit(_ submission: OcrBatchSubmission, songs: [Song]) throws -> OcrBatch {
        if try batches.reconcileReceipt(scoreStore: scores), let reconciled = try batches.load() { return reconciled }
        let charts = Dictionary(uniqueKeysWithValues: songs.flatMap(\.charts).map { ($0.id, $0) })
        let candidates = try submission.records.map { record in
            guard let chart = charts[record.chartID] else { throw OcrBatchStore.Failure.invalidItem }
            return BatchScoreCandidate(chart: chart, record: record, previouslyConfirmed: true)
        }
        _ = try scores.commitBatch(id: submission.receiptID, contentFingerprint: submission.contentFingerprint,
                                   candidates: candidates)
        guard try batches.reconcileReceipt(scoreStore: scores), let result = try batches.load() else {
            throw OcrBatchStore.Failure.receiptMismatch
        }
        return result
    }
}
