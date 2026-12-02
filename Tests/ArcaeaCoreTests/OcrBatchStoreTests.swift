import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ArcaeaCore

final class OcrBatchStoreTests: XCTestCase {
    func testSelectedRowsCommitInImportOrderAndDeselectKeepsDraftForSecondSave() throws {
        let root = try directory()
        let batchRoot = root.appendingPathComponent("batch")
        let store = try OcrBatchStore(root: batchRoot)
        let batchID = try store.create().id
        let chart = Chart(id: 1, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil)
        let database = try ScoreStore(databaseURL: root.appendingPathComponent("scores.db"))
        var rows: [OcrBatchItem] = []
        for (index, score) in [9_100_000, 9_200_000, 9_800_000].enumerated() {
            var row = try XCTUnwrap(store.append(data: image(seed: CGFloat(index) / 3), suggestedName: "\(index).jpg").items.last)
            row.status = .review
            row.draft = .options
            try store.saveItem(row)
            let record = ScoreRecord(chartID: chart.id, score: score, updatedAt: Int64(index + 1), cleared: true)
            rows.append(try XCTUnwrap(store.select(batchID: batchID, itemID: row.id, selected: true, record: record).items.last))
        }
        let held = rows[1]
        let deselected = try store.select(batchID: batchID, itemID: held.id, selected: false)
        XCTAssertEqual(deselected.items[1].confirmedRecord, held.confirmedRecord)
        XCTAssertEqual(deselected.items[1].draft, held.draft)
        XCTAssertThrowsError(try store.freezeConfirmation(batchID: UUID(), itemIDs: [rows[0].id]))
        XCTAssertThrowsError(try store.freezeConfirmation(batchID: batchID, itemIDs: [held.id]))
        XCTAssertThrowsError(try store.freezeConfirmation(batchID: batchID, itemIDs: []))

        let first = try store.freezeConfirmation(batchID: batchID, itemIDs: [rows[2].id, rows[0].id])
        XCTAssertEqual(first.itemIDs, [rows[0].id, rows[2].id])
        XCTAssertEqual(first.records, [rows[0], rows[2]].compactMap(\.confirmedRecord))
        XCTAssertNotEqual(first.receiptID, batchID)
        _ = try database.commitBatch(id: first.receiptID, contentFingerprint: first.contentFingerprint,
            candidates: first.records.map { BatchScoreCandidate(chart: chart, record: $0) })
        let reopened = try OcrBatchStore(root: batchRoot)
        XCTAssertTrue(try reopened.reconcileReceipt(scoreStore: database))
        XCTAssertEqual(try reopened.load()?.items.map(\.status), [.saved, .review, .saved])
        XCTAssertEqual(try reopened.load()?.items[1].draft, held.draft)
        XCTAssertThrowsError(try reopened.saveItem(rows[0]))
        XCTAssertThrowsError(try reopened.retry(itemID: rows[0].id))
        XCTAssertThrowsError(try reopened.restoreImage(itemID: rows[0].id, data: image(seed: 0)))
        XCTAssertThrowsError(try reopened.skip(itemID: rows[0].id))
        XCTAssertFalse(try reopened.reconcileReceipt(scoreStore: database))
        try reopened.select(batchID: batchID, itemID: held.id, selected: true)
        let second = try reopened.freezeConfirmation(batchID: batchID, itemIDs: [held.id])
        XCTAssertNotEqual(second.receiptID, first.receiptID)
        _ = try database.commitBatch(id: second.receiptID, contentFingerprint: second.contentFingerprint,
            candidates: second.records.map { BatchScoreCandidate(chart: chart, record: $0) })
        XCTAssertTrue(try reopened.reconcileReceipt(scoreStore: database))
        XCTAssertEqual(try database.allScores()[chart.id]?.value, 9_800_000)
        XCTAssertEqual(try database.history().count, 1)
        XCTAssertEqual(try reopened.load()?.status, .saved)
    }

    func testPartialReceiptSurvivesUndoAndLastPendingRemovalClosesBatch() throws {
        let root = try directory()
        let batchRoot = root.appendingPathComponent("batch")
        let store = try OcrBatchStore(root: batchRoot)
        let batchID = try store.create().id
        let chart = Chart(id: 1, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil)
        let database = try ScoreStore(databaseURL: root.appendingPathComponent("scores.db"))
        var staged = try store.append(data: image(), suggestedName: "first.jpg").items[0]
        try store.append(data: image(), suggestedName: "copy.jpg")
        let pending = try store.append(data: image(seed: 0.7), suggestedName: "pending.jpg").items[2]
        staged.status = .confirmed
        staged.confirmedRecord = ScoreRecord(chartID: chart.id, score: 9_000_000, updatedAt: 42)
        try store.saveItem(staged)
        let frozen = try store.freezeConfirmation(batchID: batchID, itemIDs: [staged.id])
        let write = try database.commitBatch(id: frozen.receiptID, contentFingerprint: frozen.contentFingerprint,
            candidates: frozen.records.map { BatchScoreCandidate(chart: chart, record: $0) })
        try database.restore(database.previewRestore(historyID: XCTUnwrap(write.receipt.historyID)))
        let reopened = try OcrBatchStore(root: batchRoot)
        XCTAssertTrue(try reopened.reconcileReceipt(scoreStore: database))
        XCTAssertEqual(try reopened.load()?.items.map(\.status), [.saved, .skipped, .ready])
        XCTAssertThrowsError(try reopened.freezeConfirmation(batchID: batchID, itemIDs: [staged.id]))
        XCTAssertTrue(try database.allScores().isEmpty)
        XCTAssertEqual(try reopened.remove(itemID: pending.id).status, .saved)
        XCTAssertEqual(try OcrBatchStore(root: batchRoot).load()?.status, .saved)
        XCTAssertNotEqual(try reopened.create().id, batchID)
    }

    func testRemoveMissingOriginalAlsoRemovesDuplicateReferencesAndPreservesOtherDrafts() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        try store.create()
        let first = try store.append(data: image(seed: 0.2), suggestedName: "first.jpg").items[0]
        try store.append(data: image(seed: 0.2), suggestedName: "duplicate.jpg")
        var retained = try store.append(data: image(seed: 0.7), suggestedName: "keep.jpg").items[2]
        retained.diagnostics = "keep"
        try store.saveItem(retained)
        try FileManager.default.removeItem(at: store.imageURL(itemID: first.id))
        let removed = try store.remove(itemID: first.id)
        XCTAssertEqual(removed.items, [retained])
        XCTAssertEqual(try OcrBatchStore(root: root).load()?.items, [retained])
        try store.skip(itemID: retained.id)
        _ = try store.freezeConfirmation()
        XCTAssertThrowsError(try store.remove(itemID: retained.id))
    }

    func testAppendDeduplicatesAndKeepsOlderImagesAndIndependentDraftsAcrossRestart() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        let first = try store.append(data: image(seed: 0.2), suggestedName: "first.jpg")
        var item = first.items[0]
        item.draft = .editScore(chartId: 99, reading: nil, reviewTitle: "draft", scoreText: "9876543",
                               farText: "1", lostText: "2", shinyText: "3", clearedIndex: 2)
        item.boxes[.title] = OcrRegionBox(x: 0.1, y: 0.2, w: 0.3, h: 0.4)
        _ = try store.saveItem(item)
        let originalURL = try store.imageURL(itemID: item.id)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                             ofItemAtPath: originalURL.path)
        _ = try store.append(data: image(seed: 0.7), suggestedName: "second.jpg")
        let appended = try store.append(data: image(seed: 0.2), suggestedName: "duplicate.jpg")
        XCTAssertEqual(appended.items[2].duplicateOf, item.id)
        XCTAssertEqual(appended.items[2].status, .skipped)
        let reopened = try OcrBatchStore(root: root)
        let restored = try XCTUnwrap(reopened.load())
        XCTAssertEqual(restored.items[0].draft, item.draft)
        XCTAssertEqual(restored.items[0].boxes, item.boxes)
        XCTAssertNil(restored.items[1].draft)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
    }

    func testLimitsAndPartialIngestionKeepAcceptedItems() throws {
        let store = try OcrBatchStore(root: directory())
        _ = try store.create()
        for _ in 0..<20 { _ = try store.append(data: image(), suggestedName: "same.jpg") }
        XCTAssertThrowsError(try store.append(data: image(), suggestedName: "21.jpg"))
        XCTAssertEqual(try store.load()?.items.count, 20)
        let limited = try OcrBatchStore(root: directory(), limits: .init(maxItems: 20, maxImageBytes: 64, maxTotalBytes: 96))
        _ = try limited.create()
        XCTAssertThrowsError(try limited.append(data: image(), suggestedName: "large.jpg"))
        XCTAssertEqual(try limited.load()?.items.count, 0)
        let bytes = try image()
        let totalLimited = try OcrBatchStore(root: directory(), limits: .init(maxTotalBytes: bytes.count))
        _ = try totalLimited.create()
        _ = try totalLimited.append(data: bytes, suggestedName: "accepted.jpg")
        XCTAssertThrowsError(try totalLimited.append(data: image(seed: 0.9), suggestedName: "over.jpg"))
        XCTAssertEqual(try totalLimited.load()?.items.count, 1)
    }

    func testRotatedSourceIsRetainedAndBothFilesCountTowardDurableBudget() throws {
        let root = try directory()
        let data = try image(orientation: 6)
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        let batch = try store.append(data: data, suggestedName: "rotated.jpg")
        let item = batch.items[0]
        XCTAssertEqual(item.pixelWidth, 20)
        XCTAssertEqual(item.pixelHeight, 40)
        XCTAssertNotEqual(item.imagePath, item.sourcePath)
        let source = root.appendingPathComponent(batch.id.uuidString).appendingPathComponent(item.sourcePath)
        XCTAssertEqual(try Data(contentsOf: source), data)
        XCTAssertEqual(batch.totalBytes, data.count + item.byteCount)
        let limitedRoot = try directory()
        let limited = try OcrBatchStore(root: limitedRoot, limits: .init(maxTotalBytes: data.count))
        let empty = try limited.create()
        XCTAssertThrowsError(try limited.append(data: data, suggestedName: "rotated.jpg"))
        XCTAssertEqual(try limited.load()?.items.count, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: limitedRoot.appendingPathComponent(empty.id.uuidString).path).isEmpty)
    }

    func testRestartPausesProcessingAndRetainsFailedDraftThenRetrySkipAndCancel() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        let batch = try store.append(data: image(), suggestedName: "one.jpg")
        var item = batch.items[0]
        item.status = .processing
        item.draft = .failure(message: "kept")
        item.diagnostics = "local log"
        _ = try store.saveItem(item)
        let restarted = try OcrBatchStore(root: root)
        let restored = try XCTUnwrap(restarted.load())
        XCTAssertEqual(restored.status, .paused)
        XCTAssertEqual(restored.items[0].status, .review)
        XCTAssertEqual(restored.items[0].draft, item.draft)
        XCTAssertEqual(restored.items[0].diagnostics, "local log")
        let retry = try restarted.retry(itemID: item.id)
        XCTAssertEqual(retry.items[0].status, .ready)
        XCTAssertEqual(try restarted.skip(itemID: item.id).items[0].status, .skipped)
        XCTAssertEqual(try restarted.cancel().status, .cancelled)
        XCTAssertThrowsError(try restarted.append(data: image(), suggestedName: "late.jpg"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(batch.id.uuidString).path))
    }

    func testMissingImageRetainsDraftAndRejectsUnsafeManifestAndOversizedReads() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        var item = try store.append(data: image(), suggestedName: "one.jpg").items[0]
        item.draft = .options
        _ = try store.saveItem(item)
        try FileManager.default.removeItem(at: store.imageURL(itemID: item.id))
        let reopened = try OcrBatchStore(root: root)
        let missing = try XCTUnwrap(reopened.load())
        XCTAssertEqual(missing.items[0].status, .failed)
        XCTAssertEqual(missing.items[0].draft, .options)
        var malicious = missing
        malicious.items[0].imagePath = "../outside.jpg"
        try JSONEncoder().encode(malicious).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        XCTAssertThrowsError(try OcrBatchStore(root: root).load())
        let file = root.appendingPathComponent("oversized")
        try Data(repeating: 7, count: 101).write(to: file)
        XCTAssertThrowsError(try OcrBoundedFile.read(file, maximumBytes: 100))
    }

    func testFreezePersistsFingerprintAndPreventsChangesUntilReceiptReconciliation() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        var item = try store.append(data: image(), suggestedName: "one.jpg").items[0]
        item.status = .confirmed
        item.confirmedRecord = ScoreRecord(chartID: 1, score: 9_876_543, updatedAt: 123, cleared: false)
        _ = try store.saveItem(item)
        let submission = try store.freezeConfirmation()
        XCTAssertEqual(submission.records[0].updatedAt, 123)
        let frozen = try XCTUnwrap(OcrBatchStore(root: root).load())
        XCTAssertEqual(frozen.submission, submission)
        XCTAssertEqual(frozen.status, .submitting)
        XCTAssertThrowsError(try store.saveItem(item))
        XCTAssertThrowsError(try store.append(data: image(), suggestedName: "late.jpg"))
        XCTAssertThrowsError(try store.cancel())
        let database = try ScoreStore(databaseURL: root.appendingPathComponent("scores.db"))
        XCTAssertFalse(try store.reconcileReceipt(scoreStore: database))
        XCTAssertEqual(try store.resumeReview(scoreStore: database).status, .paused)
    }

    func testManifestWriteFailurePreventsConfirmationAndKeepsImage() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        var item = try store.append(data: image(), suggestedName: "one.jpg").items[0]
        item.status = .confirmed
        item.confirmedRecord = ScoreRecord(chartID: 1, score: 9_000_000, updatedAt: 44)
        _ = try store.saveItem(item)
        let manifest = root.appendingPathComponent("active.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        let database = try ScoreStore(databaseURL: root.appendingPathComponent("scores.db"))
        let chart = Chart(id: 1, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil)
        XCTAssertThrowsError(try {
            let submission = try store.freezeConfirmation()
            return try database.commitBatch(id: submission.batchID, contentFingerprint: submission.contentFingerprint,
                                            candidates: submission.records.map { BatchScoreCandidate(chart: chart, record: $0) })
        }())
        XCTAssertTrue(try database.allScores().isEmpty)
        XCTAssertNil(try database.batchReceipt(id: XCTUnwrap(store.load()?.id)))
        let imageURL = try store.imageURL(itemID: item.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
    }

    func testMissingImageCanBeReselectedAtFullCapacityWithoutDiscardingDraft() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root, limits: .init(maxItems: 1))
        _ = try store.create()
        let data = try image()
        var item = try store.append(data: data, suggestedName: "one.jpg").items[0]
        item.draft = .options
        _ = try store.saveItem(item)
        try FileManager.default.removeItem(at: store.imageURL(itemID: item.id))
        let reopened = try OcrBatchStore(root: root, limits: .init(maxItems: 1))
        XCTAssertEqual(try reopened.load()?.items[0].status, .failed)
        XCTAssertThrowsError(try reopened.restoreImage(itemID: item.id, data: image(seed: 0.1)))
        let restored = try reopened.restoreImage(itemID: item.id, data: data)
        XCTAssertEqual(restored.items.count, 1)
        XCTAssertEqual(restored.items[0].draft, .options)
        XCTAssertEqual(restored.items[0].status, .review)
        let imageURL = try reopened.imageURL(itemID: item.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
    }

    func testSQLCommitBeforeManifestCompletionReconcilesWithoutCatalogAndSurvivesUndo() throws {
        let root = try directory()
        let batchRoot = root.appendingPathComponent("batch")
        let store = try OcrBatchStore(root: batchRoot)
        _ = try store.create()
        var item = try store.append(data: image(), suggestedName: "one.jpg").items[0]
        item.status = .confirmed
        item.confirmedRecord = ScoreRecord(chartID: 1, score: 9_000_000, updatedAt: 44, cleared: true)
        _ = try store.saveItem(item)
        let submission = try store.freezeConfirmation()
        let database = try ScoreStore(databaseURL: root.appendingPathComponent("scores.db"))
        let chart = Chart(id: 1, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil)
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: batchRoot.appendingPathComponent("active.json"))) as? [String: Any]
        let oldSubmission = try XCTUnwrap(manifest?["submission"] as? [String: Any])
        XCTAssertNil(oldSubmission["itemIDs"])
        XCTAssertNil(oldSubmission["submissionID"])
        XCTAssertEqual(submission.receiptID, submission.batchID)
        let result = try database.commitBatch(
            id: submission.batchID, contentFingerprint: submission.contentFingerprint,
            candidates: submission.records.map { BatchScoreCandidate(chart: chart, record: $0) }
        )
        let imageURL = try store.imageURL(itemID: item.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
        let afterCrash = try OcrBatchStore(root: batchRoot)
        XCTAssertTrue(try afterCrash.reconcileReceipt(scoreStore: database))
        XCTAssertEqual(try afterCrash.load()?.status, .saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageURL.path))
        XCTAssertThrowsError(try afterCrash.cancel())
        try database.restore(database.previewRestore(historyID: XCTUnwrap(result.receipt.historyID)))
        XCTAssertTrue(try OcrBatchStore(root: batchRoot).reconcileReceipt(scoreStore: database))
        XCTAssertTrue(try database.allScores().isEmpty)
    }

    func testMismatchedReceiptFailsClosedAndRetainsImageAndFrozenDraft() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root.appendingPathComponent("batch"))
        _ = try store.create()
        var item = try store.append(data: image(), suggestedName: "one.jpg").items[0]
        item.status = .confirmed
        item.draft = .options
        item.confirmedRecord = ScoreRecord(chartID: 1, score: 9_000_000, updatedAt: 44)
        _ = try store.saveItem(item)
        let submission = try store.freezeConfirmation()
        let database = try ScoreStore(databaseURL: root.appendingPathComponent("scores.db"))
        _ = try database.commitBatch(id: submission.batchID, contentFingerprint: ScoreStore.batchFingerprint(records: []), candidates: [])
        XCTAssertThrowsError(try store.reconcileReceipt(scoreStore: database))
        XCTAssertThrowsError(try store.resumeReview(scoreStore: database))
        XCTAssertEqual(try store.load()?.submission, submission)
        XCTAssertEqual(try store.load()?.items[0].draft, .options)
        let imageURL = try store.imageURL(itemID: item.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
    }

    func testOversizedDraftAndSymlinkAreRejectedWithoutMutatingDurableItem() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        let batch = try store.append(data: image(), suggestedName: "one.jpg")
        var item = batch.items[0]
        item.draft = .failure(message: String(repeating: "x", count: 65_537))
        XCTAssertThrowsError(try store.saveItem(item))
        XCTAssertNil(try store.load()?.items[0].draft)
        let outside = try directory().appendingPathComponent("outside.jpg")
        try image().write(to: outside)
        let imageURL = try store.imageURL(itemID: item.id)
        try FileManager.default.removeItem(at: imageURL)
        try FileManager.default.createSymbolicLink(at: imageURL, withDestinationURL: outside)
        XCTAssertThrowsError(try OcrBatchStore(root: root).load())
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testOversizedManifestIsRejectedAndFailedItemCanRetryWithoutLosingDraft() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        _ = try store.create()
        var item = try store.append(data: image(), suggestedName: "one.jpg").items[0]
        item.status = .failed
        item.error = "recognition timed out"
        item.draft = .failure(message: "correct manually")
        _ = try store.saveItem(item)
        let retried = try store.retry(itemID: item.id)
        XCTAssertNil(retried.items[0].error)
        XCTAssertEqual(retried.items[0].draft, item.draft)
        XCTAssertEqual(retried.items[0].status, .ready)
        try Data(repeating: 32, count: 2 * 1024 * 1024 + 1).write(to: root.appendingPathComponent("active.json"), options: .atomic)
        XCTAssertThrowsError(try OcrBatchStore(root: root).load())
    }

    func testBatchDirectoryRejectsExistingRegularFileAndSymlink() throws {
        let root = try directory()
        let store = try OcrBatchStore(root: root)
        let batch = try store.create()
        let batchDirectory = root.appendingPathComponent(batch.id.uuidString)
        let marker = Data("preserve existing file".utf8)
        try marker.write(to: batchDirectory)
        XCTAssertThrowsError(try store.append(data: image(), suggestedName: "blocked.jpg")) { error in
            guard let failure = error as? OcrBatchStore.Failure,
                  case .unsafePath = failure else { return XCTFail("Unexpected error \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: batchDirectory), marker)
        try FileManager.default.removeItem(at: batchDirectory)
        let outside = try directory()
        try FileManager.default.createSymbolicLink(at: batchDirectory, withDestinationURL: outside)
        XCTAssertThrowsError(try store.append(data: image(), suggestedName: "blocked.jpg")) { error in
            guard let failure = error as? OcrBatchStore.Failure,
                  case .unsafePath = failure else { return XCTFail("Unexpected error \(error)") }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        XCTAssertEqual(try store.load()?.items.count, 0)
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func image(seed: CGFloat = 0.5, orientation: Int = 1) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 160, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: seed, green: 0.2, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
