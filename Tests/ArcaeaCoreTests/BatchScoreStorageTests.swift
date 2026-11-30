import Foundation
import XCTest
@testable import ArcaeaCore

final class BatchScoreStorageTests: XCTestCase {
    func testHighestScoreStableTieJudgmentsClearAndUnknownRowsSurvive() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try store.save(chart: chart(999), score: 10, judgments: nil, cleared: nil, updatedAt: 1)
        try store.save(chart: chart(1), score: 10_000_007, judgments: nil, cleared: false, updatedAt: 1)
        let first = candidate(1, 10_000_007, pure: 100, shiny: 7, far: 0, lost: 0, cleared: nil)
        let result = try commit(store, candidates: [candidate(1, 9_000_000, cleared: true), first, candidate(1, 10_000_007, cleared: true), candidate(2, 9_900_000), candidate(2, 9_800_000)], historyTimestamp: 5)
        XCTAssertEqual(result.snapshot.scores[1]?.judgments, Judgments(pure: 100, shinyPure: 7, far: 0, lost: 0))
        XCTAssertEqual(result.snapshot.scores[1]?.cleared, true)
        XCTAssertEqual(result.snapshot.scores[2]?.value, 9_900_000)
        XCTAssertEqual(result.snapshot.scores[999]?.value, 10)
        XCTAssertEqual(result.receipt.summary, ScoreChangeSummary(added: 1, modified: 1, deleted: 0))
        XCTAssertEqual(result.snapshot.history.first?.source, .batchOCR)
        XCTAssertEqual(result.snapshot.history.count, 3)
    }

    func testExistingJudgmentsWinAndHigherScoreDoesNotInheritLowerJudgmentsOrClear() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let judgments = Judgments(pure: 100, shinyPure: 7, far: 0, lost: 0)
        try store.save(chart: chart(1), score: 10_000_007, judgments: judgments, cleared: true, updatedAt: 1)
        _ = try commit(store, candidates: [candidate(1, 10_000_007)])
        XCTAssertEqual(try store.allScores()[1]?.judgments, judgments)
        _ = try commit(store, candidates: [candidate(1, 10_000_008, pure: 100, cleared: nil)])
        let records = try store.decodeBackup(store.encodeBackup()).scores
        XCTAssertEqual(records.first?.pure, 100)
        XCTAssertNil(records.first?.shinyPure)
        XCTAssertNil(records.first?.cleared)
    }

    func testReceiptSurvivesReopenAndUndoAndRejectsDifferentContent() throws {
        let url = try temporaryURL()
        let id = UUID()
        let candidates = [candidate(1, 9_900_000)]
        let store = try ScoreStore(databaseURL: url)
        let first = try commit(store, id: id, candidates: candidates, historyTimestamp: 1)
        try store.restore(store.previewRestore(historyID: XCTUnwrap(first.receipt.historyID)))
        let reopened = try ScoreStore(databaseURL: url)
        let repeated = try commit(reopened, id: id, candidates: candidates)
        XCTAssertTrue(repeated.alreadyCommitted)
        XCTAssertEqual(repeated.receipt, first.receipt)
        XCTAssertTrue(repeated.snapshot.scores.isEmpty)
        XCTAssertEqual(try reopened.batchReceipt(id: id), first.receipt)
        XCTAssertThrowsError(try commit(reopened, id: id, candidates: [candidate(1, 9_800_000)]))
    }

    func testEmptyAndNoOpBatchesReceiveDurableReceiptsWithoutHistory() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let empty = try commit(store, candidates: [])
        XCTAssertNil(empty.receipt.historyID)
        XCTAssertEqual(empty.receipt.summary, ScoreChangeSummary(added: 0, modified: 0, deleted: 0))
        XCTAssertTrue(empty.snapshot.history.isEmpty)
        _ = try commit(store, candidates: [candidate(1, 9_900_000)])
        let noOp = try commit(store, candidates: [candidate(1, 9_800_000)])
        XCTAssertNil(noOp.receipt.historyID)
        XCTAssertEqual(noOp.snapshot.history.count, 1)
    }

    func testInvalidCandidateAndReceiptFailureRollBackWholeCommit() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let id = UUID()
        XCTAssertThrowsError(try commit(store, id: id, candidates: [candidate(1, 9_900_000), candidate(2, 10_000_101)]))
        XCTAssertTrue(try store.allScores().isEmpty)
        XCTAssertNil(try store.batchReceipt(id: id))
        let db = try SQLiteDatabase(path: url.path, readOnly: false)
        try db.execute("CREATE TRIGGER fail_receipt BEFORE INSERT ON batch_score_receipts BEGIN SELECT RAISE(ABORT, 'fixture'); END")
        XCTAssertThrowsError(try commit(store, id: id, candidates: [candidate(1, 9_900_000)]))
        XCTAssertTrue(try store.history().isEmpty)
        XCTAssertTrue(try store.allScores().isEmpty)
        XCTAssertNil(try store.batchReceipt(id: id))
        try db.execute("DROP TRIGGER fail_receipt")
        XCTAssertFalse(try commit(store, id: id, candidates: [candidate(1, 9_900_000)]).alreadyCommitted)
    }

    func testFingerprintIsCanonicalOrderSensitiveAndCannotBeReusedForDifferentCandidates() throws {
        XCTAssertEqual(try ScoreStore.batchFingerprint(records: []), "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945")
        let first = candidate(1, 9_900_000)
        let second = candidate(2, 9_800_000)
        XCTAssertNotEqual(try ScoreStore.batchFingerprint(records: [first.record, second.record]),
                          try ScoreStore.batchFingerprint(records: [second.record, first.record]))
        let store = try ScoreStore(databaseURL: temporaryURL())
        let id = UUID()
        _ = try commit(store, id: id, candidates: [first])
        let wrongFingerprint = try ScoreStore.batchFingerprint(records: [first.record])
        XCTAssertThrowsError(try store.commitBatch(id: id, contentFingerprint: wrongFingerprint, candidates: [second]))
        XCTAssertEqual(try store.allScores().keys.sorted(), [1])
    }

    func testReceiptRecognitionPrecedesCatalogValidationAfterReopen() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let id = UUID()
        let original = candidate(1, 10_000_007)
        let first = try commit(store, id: id, candidates: [original])
        let invalidCurrentChart = Chart(id: 1, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 0, version: "changed", variant: nil)
        let changed = BatchScoreCandidate(chart: invalidCurrentChart, record: original.record)
        let repeated = try commit(ScoreStore(databaseURL: url), id: id, candidates: [changed])
        XCTAssertTrue(repeated.alreadyCommitted)
        XCTAssertEqual(repeated.receipt, first.receipt)
    }

    func testSameBatchFromTwoConnectionsIsCommittedOnceAndValidationRejectsPartialInvalidRows() throws {
        let url = try temporaryURL()
        let first = try ScoreStore(databaseURL: url)
        let second = try ScoreStore(databaseURL: url)
        let id = UUID()
        _ = try commit(first, id: id, candidates: [candidate(1, 9_900_000, cleared: false)])
        XCTAssertTrue(try commit(second, id: id, candidates: [candidate(1, 9_900_000, cleared: false)]).alreadyCommitted)
        XCTAssertEqual(try second.history().count, 1)
        XCTAssertThrowsError(try commit(first, candidates: [candidate(2, 9_900_000, pure: 101)]))
        XCTAssertThrowsError(try commit(first, candidates: [candidate(2, 10_000_007, pure: 100, shiny: 8, far: 0, lost: 0)]))
        XCTAssertThrowsError(try commit(first, candidates: Array(repeating: candidate(2, 9_900_000), count: 21)))
        XCTAssertEqual(try first.allScores().keys.sorted(), [1])
    }

    func testStableFirstCompleteJudgmentsWinTiesAndExistingCompleteJudgmentsStay() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let first = candidate(1, 9_000_000, pure: 90, shiny: 0, far: 0, lost: 10, cleared: false)
        let second = candidate(1, 9_000_000, pure: 80, shiny: 0, far: 20, lost: 0, cleared: true)
        _ = try commit(store, candidates: [candidate(1, 9_000_000, pure: 90), first, second])
        XCTAssertEqual(try store.allScores()[1]?.judgments, Judgments(pure: 90, shinyPure: 0, far: 0, lost: 10))
        XCTAssertEqual(try store.allScores()[1]?.cleared, true)
        let noOp = try commit(store, candidates: [second])
        XCTAssertNil(noOp.receipt.historyID)
        XCTAssertEqual(noOp.snapshot.scores[1]?.judgments, Judgments(pure: 90, shinyPure: 0, far: 0, lost: 10))
    }

    func testBatchSnapshotReopenAndHistoryRestoreUseSameBest50Data() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let song = Song(id: 1, title: "Test", artist: "Artist", pack: "Pack", charts: [chart(1), chart(2)])
        let batch = try commit(store, candidates: [candidate(1, 10_000_000, cleared: true), candidate(2, 9_800_000, cleared: false)])
        let best = LocalBest.from(songs: [song], scores: batch.snapshot.scores)
        XCTAssertEqual(best.entries.map(\.chart.id), [1, 2])
        XCTAssertEqual(best.b50, 21.2 / 50, accuracy: 1e-10)
        XCTAssertEqual(best.b10, 21.2 / 10, accuracy: 1e-10)
        XCTAssertEqual(best.estimatedPtt, 42.4 / 60, accuracy: 1e-10)
        let reopened = try ScoreStore(databaseURL: url)
        XCTAssertEqual(try reopened.readState(), batch.snapshot)
        try reopened.restore(reopened.previewRestore(historyID: XCTUnwrap(batch.receipt.historyID)))
        XCTAssertEqual(LocalBest.from(songs: [song], scores: try reopened.allScores()).entries.count, 0)
        XCTAssertEqual(try store.allScores().count, 0)
    }

    private func commit(_ store: ScoreStore, id: UUID = UUID(), candidates: [BatchScoreCandidate], historyTimestamp: Int64 = 5) throws -> BatchScoreCommit {
        try store.commitBatch(id: id, contentFingerprint: ScoreStore.batchFingerprint(records: candidates.map(\.record)), candidates: candidates, historyTimestamp: historyTimestamp)
    }
    private func chart(_ id: Int) -> Chart { Chart(id: id, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil) }
    private func candidate(_ id: Int, _ score: Int, pure: Int? = nil, shiny: Int? = nil, far: Int? = nil, lost: Int? = nil, cleared: Bool? = nil) -> BatchScoreCandidate {
        BatchScoreCandidate(chart: chart(id), record: ScoreRecord(chartID: id, score: score, updatedAt: 2, pure: pure, shinyPure: shiny, far: far, lost: lost, cleared: cleared))
    }
    private func temporaryURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("scores.db")
    }
}
