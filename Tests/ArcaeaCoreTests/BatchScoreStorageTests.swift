import Foundation
import XCTest
@testable import ArcaeaCore

final class BatchScoreStorageTests: XCTestCase {
    func testIndependentWinnersSurviveBothOrdersBackupUndoAndStaleCorrection() throws {
        let chart = Chart(id: 44, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 1_000, version: "1", variant: nil)
        let high = ScoreRecord(chartID: chart.id, score: 9_980_950, updatedAt: 11, pure: 997, shinyPure: 950, far: 2, lost: 1, cleared: true)
        let full = ScoreRecord(chartID: chart.id, score: 9_970_950, updatedAt: 12, pure: 994, shinyPure: 950, far: 6, lost: 0, clearType: .fullRecall)
        let expectedFull = ScorePlay(score: full.score, updatedAt: 12, pure: 994, shinyPure: 950, far: 6, lost: 0, clearType: .fullRecall)
        for order in [[high, full], [full, high]] {
            let url = try temporaryURL()
            let store = try ScoreStore(databaseURL: url)
            let candidates = order.map { BatchScoreCandidate(chart: chart, record: $0) }
            let saved = try commit(store, candidates: candidates)
            let pair = try XCTUnwrap(saved.snapshot.records[chart.id])
            XCTAssertEqual(pair.highScore, high.highScore)
            XCTAssertEqual(pair.bestClear, expectedFull)
            let song = Song(id: 1, title: "Test", artist: "", pack: "", charts: [chart])
            XCTAssertEqual(LocalBest.from(songs: [song], scores: saved.snapshot.scores).entries.first?.record, high.localScore)
            let backup = try store.encodeBackup()
            let reopened = try ScoreStore(databaseURL: url)
            let corrected = ScorePlay(score: 9_000_000, updatedAt: 13, clearType: .trackLost)
            try reopened.correct(chart: chart, expected: expectedFull, replacement: corrected)
            XCTAssertThrowsError(try store.correct(chart: chart, expected: expectedFull, replacement: corrected))
            let preview = try reopened.previewBackupRestore(data: backup)
            XCTAssertEqual(preview.diff.modified.first?.before.bestClear, high.highScore)
            XCTAssertEqual(preview.diff.modified.first?.after, pair)
            try reopened.restoreBackup(preview)
            try reopened.delete(chartId: chart.id)
            try reopened.restore(reopened.previewRestore(historyID: XCTUnwrap(reopened.history().first?.id)))
            XCTAssertEqual(try reopened.readState().records[chart.id], pair)
            XCTAssertTrue(try commit(store, id: saved.receipt.id, candidates: candidates).alreadyCommitted)
        }
    }

    func testHigherUnknownAndCorrectedSharedWinnerKeepTheirOwnClearBonus() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let chart = chart(1)
        let high = ScorePlay(score: 10_000_000, updatedAt: 1, clearType: .unknown)
        try store.addPlay(chart: chart, play: high)
        let full = ScorePlay(score: 9_000_000, updatedAt: 2, clearType: .fullRecall)
        let first = try commit(store, candidates: [BatchScoreCandidate(chart: chart, record: ScoreRecord(chartID: chart.id, play: full))])
        XCTAssertEqual(first.receipt.summary.modified, 1)
        XCTAssertEqual(first.snapshot.records[chart.id]?.bestClear, full)
        let song = Song(id: 1, title: "Test", artist: "", pack: "", charts: [chart])
        XCTAssertEqual(LocalBest.from(songs: [song], scores: first.snapshot.scores).entries.first?.rating, 11)
        let undo = try store.previewRestore(historyID: XCTUnwrap(first.receipt.historyID))
        XCTAssertEqual(undo.diff.modified.first?.before.highScore, undo.diff.modified.first?.after.highScore)
        try store.restore(undo)
        let corrected = ScorePlay(score: 9_500_000, updatedAt: 3, pure: 90, clearType: .trackLost)
        try store.correct(chart: chart, expected: high, replacement: corrected)
        let result = try XCTUnwrap(store.readState().records[chart.id])
        XCTAssertEqual(result.highScore, corrected)
        XCTAssertEqual(result.bestClear, corrected)
        XCTAssertThrowsError(try store.addPlay(chart: chart, play: ScorePlay(score: 10, updatedAt: 4, lost: 1, clearType: .pureMemory)))
    }

    func testExplicitClearLabelsRequireReachableScoresAndPreserveMissingJudgments() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let chart = Chart(id: 44, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 1_000, version: "1", variant: nil)
        let full = ScorePlay(score: 9_970_950, updatedAt: 1, clearType: .fullRecall)
        try store.addPlay(chart: chart, play: full)
        let impossibleFull = ScorePlay(score: 9_000_000, updatedAt: 2, far: 6, clearType: .fullRecall)
        XCTAssertThrowsError(try store.correct(chart: chart, expected: full, replacement: impossibleFull))
        let impossiblePerfect = ScorePlay(score: 10_000_000, updatedAt: 3, shinyPure: 1, clearType: .pureMemory)
        XCTAssertThrowsError(try commit(store, candidates: [BatchScoreCandidate(chart: chart, record: ScoreRecord(chartID: chart.id, play: impossiblePerfect))]))
        let unreachable = ScorePlay(score: 9_971_000, updatedAt: 4, clearType: .fullRecall)
        XCTAssertThrowsError(try store.addPlay(chart: chart, play: unreachable))
        let contradictory = ScorePlay(score: full.score, updatedAt: 5, pure: 994, shinyPure: 950, far: 6, lost: 0, clearType: .trackLost)
        XCTAssertThrowsError(try store.addPlay(chart: chart, play: contradictory))
        XCTAssertThrowsError(try store.correct(chart: chart, expected: full, replacement: contradictory))
        XCTAssertThrowsError(try store.save(chart: chart, score: full.score, judgments: contradictory.localScore.judgments, cleared: false, updatedAt: 5))
        XCTAssertThrowsError(try commit(store, candidates: [BatchScoreCandidate(chart: chart, record: ScoreRecord(chartID: chart.id, play: contradictory))]))
        XCTAssertEqual(try store.readState().records[chart.id]?.bestClear, full)
        XCTAssertEqual(try store.history().count, 1)
        let perfect = ScorePlay(score: 10_000_001, updatedAt: 5, clearType: .pureMemory)
        try store.addPlay(chart: chart, play: perfect)
        XCTAssertEqual(try store.readState().records[chart.id]?.bestClear, perfect)
    }

    func testHighestScoreStableTieJudgmentsClearAndUnknownRowsSurvive() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try store.save(chart: chart(999), score: 10, judgments: nil, cleared: nil, updatedAt: 1)
        try store.save(chart: chart(1), score: 10_000_007, judgments: nil, cleared: false, updatedAt: 1)
        let first = candidate(1, 10_000_007, pure: 100, shiny: 7, far: 0, lost: 0, cleared: nil)
        let result = try commit(store, candidates: [candidate(1, 9_000_000, cleared: true), first, candidate(1, 10_000_007, cleared: true), candidate(2, 9_900_000), candidate(2, 9_800_000)], historyTimestamp: 5)
        XCTAssertNil(result.snapshot.scores[1]?.judgments)
        XCTAssertEqual(result.snapshot.scores[1]?.cleared, true)
        XCTAssertEqual(result.snapshot.records[1]?.bestClear.clearType, .clear)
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
        XCTAssertEqual(try ScoreStore.batchFingerprint(records: [first.record]), "836a7739b3408ed94ae75ab3da8e65873ef5567235011671b1f4449fb996c90b")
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

    func testEqualScoresChooseKnownDetailedHigherClearAndKeepTrueTies() throws {
        let chart = Chart(id: 44, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 1_000, version: "1", variant: nil)
        let failed = ScorePlay(score: 9_980_950, updatedAt: 1, pure: 997, shinyPure: 950, far: 2, lost: 1, clearType: .trackLost)
        let clear = ScorePlay(score: failed.score, updatedAt: 2, pure: 997, shinyPure: 950, far: 2, lost: 1, clearType: .clear)
        let later = ScorePlay(score: failed.score, updatedAt: 3, pure: 997, shinyPure: 950, far: 2, lost: 1, clearType: .clear)
        let song = Song(id: 1, title: "Test", artist: "", pack: "", charts: [chart])
        for order in [[failed, clear], [clear, failed]] {
            let store = try ScoreStore(databaseURL: temporaryURL())
            for play in order { try store.addPlay(chart: chart, play: play) }
            let noOp = try commit(store, candidates: [BatchScoreCandidate(chart: chart, record: ScoreRecord(chartID: chart.id, play: later))])
            XCTAssertNil(noOp.receipt.historyID)
            XCTAssertEqual(noOp.snapshot.records[chart.id]?.highScore, clear)
            XCTAssertEqual(noOp.snapshot.records[chart.id]?.bestClear, clear)
            let rating = Potential.playRating(constant: chart.constant, score: Int64(clear.score), cleared: true)
            XCTAssertEqual(LocalBest.from(songs: [song], scores: noOp.snapshot.scores).b50, rating / 50, accuracy: 1e-10)
        }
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
