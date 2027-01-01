import Foundation
import XCTest
@testable import ArcaeaCore

final class ScoreHistoryTests: XCTestCase {
    func testB50ImpactTracksTiesDisplacementAndMovementAcrossTheCutoff() throws {
        let charts = (1...51).reversed().map { chart($0) }
        let song = Song(id: 1, title: "Test", artist: "", pack: "", charts: charts)
        let tied = LocalScore(value: 9_500_000, judgments: nil, cleared: false, updatedAt: 1)
        let before = Dictionary(uniqueKeysWithValues: charts.map { ($0.id, tied) })
        var after = before
        after[3] = LocalScore(value: 10_000_000, judgments: nil, cleared: false, updatedAt: 2)
        after[51] = LocalScore(value: 9_800_000, judgments: nil, cleared: false, updatedAt: 2)

        let impact = ScoreHistoryB50Impact.compute(songs: [song], before: before, after: after)
        XCTAssertEqual(impact.beforeCount, 50)
        XCTAssertEqual(impact.afterCount, 50)
        XCTAssertEqual(impact.beforeEstimate, 9)
        XCTAssertEqual(impact.afterEstimate, 9.1, accuracy: 1e-10)
        XCTAssertEqual(impact.rankChanges.count, 51)
        let entry = try XCTUnwrap(impact.rankChanges[51])
        XCTAssertEqual(entry.chartID, 51)
        XCTAssertNil(entry.beforeRank)
        XCTAssertEqual(entry.afterRank, 2)
        XCTAssertEqual(entry.kind, .entered)
        XCTAssertEqual(impact.rankChanges[3]?.kind, .rose(2))
        XCTAssertEqual(impact.rankChanges[1]?.beforeRank, 1)
        XCTAssertEqual(impact.rankChanges[1]?.kind, .fell(2))
        XCTAssertEqual(impact.rankChanges[49]?.afterRank, 50)
        let exit = try XCTUnwrap(impact.rankChanges[50])
        XCTAssertEqual(exit.beforeRank, 50)
        XCTAssertNil(exit.afterRank)
        XCTAssertEqual(exit.kind, .dropped)
    }

    func testB50ImpactIgnoresMissingChartsAndStableRanksEvenWhenEstimateChanges() {
        let song = Song(id: 1, title: "Test", artist: "", pack: "", charts: [chart(1)])
        let score = LocalScore(value: 9_500_000, judgments: nil, cleared: nil, updatedAt: 1)
        let empty = ScoreHistoryB50Impact.compute(songs: [song], before: [:], after: [99: score])
        XCTAssertEqual(empty.beforeCount, 0)
        XCTAssertEqual(empty.afterCount, 0)
        XCTAssertEqual(empty.beforeEstimate, 0)
        XCTAssertEqual(empty.afterEstimate, 0)
        XCTAssertTrue(empty.rankChanges.isEmpty)

        let same = ScoreHistoryB50Impact.compute(songs: [song], before: [1: score], after: [1: score])
        XCTAssertTrue(same.rankChanges.isEmpty)
        XCTAssertEqual(same.beforeEstimate, same.afterEstimate)
        let cleared = LocalScore(value: score.value, judgments: nil, cleared: true, updatedAt: 2)
        let improved = ScoreHistoryB50Impact.compute(songs: [song], before: [1: score], after: [1: cleared])
        XCTAssertTrue(improved.rankChanges.isEmpty)
        XCTAssertGreaterThan(improved.afterEstimate, improved.beforeEstimate)
        XCTAssertEqual(ScoreHistoryB50RankDelta(chartID: 1, beforeRank: 1, afterRank: 1).kind, .unchanged)
    }

    func testSelectiveRestoreMergesWholeRecordsAndNormalizesHistoricalClears() {
        let old = ScoreRecord(chartID: 1, score: 9_000_000, updatedAt: 1)
        let deleted = ScoreRecord(chartID: 2, score: 9_100_000, updatedAt: 1)
        let kept = ScoreRecord(chartID: 3, score: 9_200_000, updatedAt: 1, pure: 42)
        let modified = ScoreRecord(chartID: 1,
            highScore: ScorePlay(score: 9_900_000, updatedAt: 2, clearType: .trackLost),
            bestClear: ScorePlay(score: 9_800_000, updatedAt: 3, clearType: .fullRecall))
        let added = ScoreRecord(chartID: 4, score: 9_400_000, updatedAt: 2, cleared: true)
        let ignored = ScoreRecord(chartID: 8, score: 9_500_000, updatedAt: 2)
        let recall = HistoricalClear(clearType: .fullRecall)
        let memory = HistoricalClear(clearType: .pureMemory)
        let result = ScoreHistory.applySelectiveRestore(
            currentScores: [old, deleted, kept], targetScores: [added, modified, ignored],
            currentClears: [1: memory, 2: recall, 3: recall, 5: recall, 6: memory],
            targetClears: [1: recall, 3: memory, 4: memory, 5: memory, 7: recall, 8: memory,
                           9: HistoricalClear(clearType: .unknown)],
            selectedChartIDs: [1, 2, 4, 5, 6, 7, 9]
        )
        XCTAssertEqual(result.scores, [modified, kept, added])
        XCTAssertEqual(result.historicalClears, [3: recall, 4: memory, 5: memory, 7: recall])
        XCTAssertTrue(StoredScoreHistory(scores: result.scores, plans: nil, historicalClears: result.historicalClears).isValid)
    }

    func testSelectiveBackupRestoresOnlyChosenChartsAndSavesUndoWithoutPlans() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try save(store, id: 1, score: 9_000_000, time: 1)
        try save(store, id: 2, score: 9_100_000, time: 2)
        try save(store, id: 3, score: 9_200_000, time: 3)
        try store.setFavorite(chartID: 3, favorite: true, updatedAt: 4)
        let before = try store.readState()
        let originalBackup = try store.encodeBackup()
        let recall = HistoricalClear(clearType: .fullRecall)
        let modified = ScoreRecord(chartID: 1, score: 9_500_000, updatedAt: 5, cleared: true)
        let added = ScoreRecord(chartID: 4, score: 9_600_000, updatedAt: 6)
        let backup = ScoreBackup(scores: [modified, added], plans: [], historicalClears: [1: recall, 5: recall, 6: recall])
        let preview = try store.previewBackupRestore(data: JSONEncoder().encode(backup))
        XCTAssertEqual(preview.diff.changedChartIDs, [1, 2, 3, 4, 5, 6])
        try store.restoreBackup(preview, selectedChartIDs: [])
        XCTAssertEqual(try store.readState(), before)

        try store.restoreBackup(preview, selectedChartIDs: [1, 2, 4, 5], historyTimestamp: 7)
        let after = try store.readState()
        XCTAssertEqual(after.records[1], modified)
        XCTAssertNil(after.records[2])
        XCTAssertEqual(after.records[3], before.records[3])
        XCTAssertEqual(after.records[4], added)
        XCTAssertEqual(after.historicalClears, [1: recall, 5: recall])
        XCTAssertEqual(after.plans, before.plans)
        XCTAssertEqual(after.history.count, before.history.count + 1)
        let undo = try store.historyDetail(id: XCTUnwrap(after.history.first?.id))
        XCTAssertEqual(undo.version.source, .backupRestore)
        XCTAssertEqual(undo.version.createdAt, 7)
        XCTAssertEqual(undo.version.summary, ScoreChangeSummary(added: 2, modified: 1, deleted: 1))
        XCTAssertNil(undo.plans)
        XCTAssertEqual(undo.scores, before.records.values.sorted { $0.chartID < $1.chartID })
        XCTAssertEqual(undo.historicalClears, before.historicalClears)
        XCTAssertThrowsError(try store.restoreBackup(preview, selectedChartIDs: [3]))
        XCTAssertEqual(try store.readState(), after)
        try store.restore(store.previewRestore(historyID: undo.version.id))
        XCTAssertEqual(try store.encodeBackup(), originalBackup)
    }

    func testSelectiveHistoryKeepsPlansUntilExplicitlyRestoredAndRecordsUndo() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let recall = HistoricalClear(clearType: .fullRecall)
        let target = ScoreBackup(scores: [
            ScoreRecord(chartID: 1, score: 9_000_000, updatedAt: 1),
            ScoreRecord(chartID: 2, score: 9_200_000, updatedAt: 2)
        ], plans: [ChartPlanRecord(chartID: 2, plan: ChartPlan(favorite: true))], historicalClears: [3: recall])
        try store.restoreBackup(store.previewBackupRestore(data: JSONEncoder().encode(target)))
        let replacement = ScoreBackup(scores: [ScoreRecord(chartID: 4, score: 9_500_000, updatedAt: 3)],
                                      plans: [], historicalClears: [4: recall])
        try store.restoreBackup(store.previewBackupRestore(data: JSONEncoder().encode(replacement)))
        let before = try store.readState()
        let id = try XCTUnwrap(before.history.first?.id)
        let preview = try store.previewRestore(historyID: id)
        XCTAssertTrue(preview.restoresPlans)
        try store.restore(preview, selectedChartIDs: [])
        XCTAssertEqual(try store.readState(), before)

        try store.restore(preview, selectedChartIDs: [1, 3], historyTimestamp: 4)
        let after = try store.readState()
        XCTAssertEqual(after.records.keys.sorted(), [1, 4])
        XCTAssertEqual(after.records[4], before.records[4])
        XCTAssertEqual(after.historicalClears, [3: recall, 4: recall])
        XCTAssertEqual(after.plans, before.plans)
        XCTAssertEqual(after.history.count, before.history.count + 1)
        let undo = try store.historyDetail(id: XCTUnwrap(after.history.first?.id))
        XCTAssertEqual(undo.version.source, .historyRestore)
        XCTAssertEqual(undo.version.createdAt, 4)
        XCTAssertEqual(undo.scores, replacement.scores)
        XCTAssertEqual(undo.historicalClears, replacement.historicalClears)
        XCTAssertNil(undo.plans)
        XCTAssertThrowsError(try store.restore(preview, selectedChartIDs: [2]))
        XCTAssertEqual(try store.readState(), after)

        try store.restore(store.previewRestore(historyID: id), selectedChartIDs: [], restorePlans: true)
        let plansOnly = try store.readState()
        XCTAssertEqual(plansOnly.records, after.records)
        XCTAssertEqual(plansOnly.historicalClears, after.historicalClears)
        XCTAssertEqual(plansOnly.plans[2]?.favorite, true)
        XCTAssertEqual(plansOnly.history.first?.includesPlans, true)
    }

    func testHistoricalClearPreservesUnknownScoreInBackupDeleteUndoAndKnownPlayMerge() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let high = ScoreRecord(chartID: 1, score: 9_100_000, updatedAt: 1, cleared: false)
        let historical = HistoricalClear(clearType: .fullRecall)
        let backup = ScoreBackup(scores: [high], plans: [], historicalClears: [1: historical, 2: historical])
        let data = try JSONEncoder().encode(backup)
        XCTAssertEqual(backup.schemaVersion, 3)
        XCTAssertEqual(ScoreBackup(scores: [high], plans: []).schemaVersion, 2)
        let preview = try store.previewBackupRestore(data: data)
        XCTAssertEqual(preview.diff.summary, ScoreChangeSummary(added: 2, modified: 0, deleted: 0))
        try store.restoreBackup(preview)
        let reopened = try ScoreStore(databaseURL: url)
        let state = try reopened.readState()
        XCTAssertEqual(state.records[1]?.highScore.clearType, .trackLost)
        XCTAssertNil(state.scores[2])
        XCTAssertEqual(state.historicalClears, [1: historical, 2: historical])
        XCTAssertEqual(try reopened.decodeBackup(reopened.encodeBackup()).historicalClears, state.historicalClears)
        try reopened.delete(chartId: 2)
        let undo = try reopened.previewRestore(historyID: XCTUnwrap(try reopened.history().first?.id))
        XCTAssertEqual(undo.diff.historicalChanges.map(\.chartID), [2])
        XCTAssertEqual(undo.diff.summary.added, 1)
        try reopened.restore(undo)
        try reopened.save(chart: chart(1), score: 9_950_000, judgments: nil, cleared: true,
                          updatedAt: 2, clearType: .fullRecall)
        XCTAssertEqual(try reopened.readState().historicalClears, [2: historical])
        XCTAssertEqual(try reopened.readState().records[1]?.bestClear.score, 9_950_000)
    }

    func testHistoricalClearWireRequiresExplicitNullAndFalse() throws {
        let clear = HistoricalClear(clearType: .pureMemory)
        let encoded = try PracticeJSON.read(JSONEncoder().encode(clear))
        XCTAssertEqual(encoded, .object(["score": .null, "scoreKnown": .bool(false), "clearType": .string("pureMemory")]))
        for invalid in [#"{"scoreKnown":false,"clearType":"clear"}"#, #"{"score":null,"clearType":"clear"}"#,
                        #"{"score":0,"scoreKnown":false,"clearType":"clear"}"#, #"{"score":null,"scoreKnown":true,"clearType":"clear"}"#,
                        #"{"score":null,"scoreKnown":false,"clearType":"clear","lost":0}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(HistoricalClear.self, from: Data(invalid.utf8)))
        }
    }

    func testHistoryStoresBeforeStateSourcesSummariesAndEmptyRestore() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try save(store, id: 1, score: 9_000_000, time: 100)
        try store.save(chart: chart(1), score: 9_100_000, judgments: nil, cleared: false,
                       updatedAt: 200, source: .ocr, historyTimestamp: 201)
        try store.delete(chartId: 1, historyTimestamp: 300)
        let history = try store.history()
        XCTAssertEqual(history.map(\.source), [.delete, .ocr, .manual])
        XCTAssertEqual(history.map(\.createdAt), [300, 201, 100])
        XCTAssertEqual(history.map(\.summary), [
            ScoreChangeSummary(added: 0, modified: 0, deleted: 1),
            ScoreChangeSummary(added: 0, modified: 1, deleted: 0),
            ScoreChangeSummary(added: 1, modified: 0, deleted: 0),
        ])
        let preview = try store.previewRestore(historyID: history[0].id)
        XCTAssertEqual(preview.diff.added.map(\.chartID), [1])
        try store.restore(preview, historyTimestamp: 400)
        XCTAssertEqual(try store.allScores()[1]?.value, 9_100_000)
        let empty = try store.previewRestore(historyID: history[2].id)
        XCTAssertEqual(empty.diff.deleted.map(\.chartID), [1])
        try store.restore(empty, historyTimestamp: 500)
        XCTAssertTrue(try store.allScores().isEmpty)
        XCTAssertEqual(try store.history().first?.source, .historyRestore)
        let undo = try store.previewRestore(historyID: XCTUnwrap(try store.history().first?.id))
        try store.restore(undo)
        XCTAssertEqual(try store.allScores()[1]?.cleared, false)
    }

    func testV3UpgradePreservesRawPartialJudgmentsUnknownIDAndClearStatesAcrossReopen() throws {
        let url = try temporaryURL()
        let database = try SQLiteDatabase(path: url.path, readOnly: false)
        try database.execute("""
            CREATE TABLE scores (chart_id INTEGER PRIMARY KEY, score INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                pure INTEGER, shiny_pure INTEGER, far INTEGER, lost INTEGER, cleared INTEGER DEFAULT 1)
            """)
        try database.execute("INSERT INTO scores VALUES (999999, 10000999, 123, 999, NULL, NULL, NULL, NULL)")
        try database.execute("INSERT INTO scores VALUES (44, 9970950, 124, 994, 950, 6, 0, 0)")
        try database.execute("PRAGMA user_version = 3")
        do {
            let store = try ScoreStore(databaseURL: url)
            try store.delete(chartId: 999999)
            let preview = try store.previewRestore(historyID: XCTUnwrap(try store.history().first?.id))
            try store.restore(preview)
            let backup = try store.decodeBackup(store.encodeBackup())
            let unknown = backup.scores.first { $0.chartID == 999999 }
            XCTAssertEqual(unknown?.pure, 999)
            XCTAssertNil(unknown?.shinyPure)
            let old = try XCTUnwrap(backup.scores.first { $0.chartID == 44 }).highScore
            XCTAssertEqual(old.clearType, .trackLost)
            let chart = Chart(id: 44, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 1_000, version: "1", variant: nil)
            try store.addPlay(chart: chart, play: ScorePlay(score: 10_000_000, updatedAt: 2, clearType: .unknown))
            let both = try store.encodeBackup()
            try store.delete(chartId: 44)
            try store.restoreBackup(store.previewBackupRestore(data: both))
            XCTAssertEqual(try store.readState().records[44]?.bestClear, old)
        }
        let reopened = try ScoreStore(databaseURL: url)
        XCTAssertEqual(try reopened.allScores()[999999]?.value, 10_000_999)
        XCTAssertNil(try reopened.allScores()[999999]?.cleared)
        XCTAssertEqual(try database.query("SELECT pure FROM scores WHERE chart_id = 999999") { $0.int("pure") }, [999])
        XCTAssertEqual(try database.userVersion, 7)
    }

    func testStaleScorePreviewRejectedButIndependentPlanEditSurvivesNormalRestore() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let second = try ScoreStore(databaseURL: url)
        try save(store, id: 1, score: 9_000_000, time: 1)
        let id = try XCTUnwrap(store.history().first?.id)
        let stale = try store.previewRestore(historyID: id)
        try save(second, id: 2, score: 9_200_000, time: 2)
        XCTAssertThrowsError(try store.restore(stale))
        let fresh = try store.previewRestore(historyID: id)
        try second.setFavorite(chartID: 1, favorite: true, updatedAt: 3)
        try store.restore(fresh)
        XCTAssertTrue(try store.allScores().isEmpty)
        XCTAssertEqual(try store.allPlans()[1]?.favorite, true)
    }

    func testV2PartialJudgmentsSurviveBackupRestore() throws {
        let url = try temporaryURL()
        let database = try SQLiteDatabase(path: url.path, readOnly: false)
        try database.execute("""
            CREATE TABLE scores (chart_id INTEGER PRIMARY KEY, score INTEGER NOT NULL, updated_at INTEGER NOT NULL, pure INTEGER)
            """)
        try database.execute("INSERT INTO scores VALUES (999999, 10000100, 5000000000, 100)")
        try database.execute("PRAGMA user_version = 2")
        let store = try ScoreStore(databaseURL: url)
        let backup = try store.encodeBackup()
        try store.delete(chartId: 999999)
        try store.restoreBackup(store.previewBackupRestore(data: backup))
        let records = try store.decodeBackup(store.encodeBackup()).scores
        XCTAssertEqual(records, [ScoreRecord(chartID: 999999, score: 10_000_100,
                                             updatedAt: 5_000_000_000, pure: 100)])
        XCTAssertNil(try store.allScores()[999999]?.judgments)
    }

    func testNoOpsAndRejectedOperationsDoNotConsumeHistoryAndRetentionIsTwenty() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try store.delete(chartId: 999)
        XCTAssertTrue(try store.history().isEmpty)
        try save(store, id: 1, score: 9_000_000, time: 1)
        try save(store, id: 1, score: 9_000_000, time: 2)
        XCTAssertEqual(try store.history().count, 1)
        XCTAssertEqual(try store.allScores()[1]?.updatedAt, 1)
        XCTAssertThrowsError(try save(store, id: 2, score: -1, time: 2))
        XCTAssertEqual(try store.history().count, 1)
        for time in 2...25 { try save(store, id: 1, score: 9_000_000 + time, time: Int64(time)) }
        XCTAssertEqual(try store.history().count, 20)
        XCTAssertEqual(try store.history().last?.createdAt, 6)
    }

    func testSameScoreWithChangedClearOrJudgmentsCreatesHistory() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try store.save(chart: chart(1), score: 9_900_099, judgments: nil, cleared: nil, updatedAt: 1)
        try store.save(chart: chart(1), score: 9_900_099, judgments: nil, cleared: false, updatedAt: 2)
        let judgments = Judgments(pure: 99, shinyPure: 99, far: 0, lost: 1)
        try store.save(chart: chart(1), score: 9_900_099, judgments: judgments, cleared: false, updatedAt: 3)
        XCTAssertEqual(try store.history().count, 3)
        XCTAssertEqual(try store.history().first?.summary.modified, 1)
    }

    func testNoOpHistoryAndBackupRestoresPreserveHistoryAndPreview() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try save(store, id: 1, score: 9_000_000, time: 1)
        let emptyID = try XCTUnwrap(store.history().first?.id)
        try store.delete(chartId: 1)
        let before = try store.readState()
        let empty = try store.previewRestore(historyID: emptyID)
        try store.restore(empty)
        try store.restore(empty)
        try store.restoreBackup(store.previewBackupRestore(data: store.encodeBackup()))
        XCTAssertEqual(try store.readState(), before)
    }

    func testPreviewCannotBeUsedAgainstAnotherDatabaseWithMatchingRevision() throws {
        let first = try ScoreStore(databaseURL: temporaryURL())
        let second = try ScoreStore(databaseURL: temporaryURL())
        try save(first, id: 1, score: 9_000_000, time: 1)
        try save(second, id: 2, score: 9_000_000, time: 1)
        let preview = try first.previewRestore(historyID: XCTUnwrap(first.history().first?.id))
        XCTAssertThrowsError(try second.restore(preview))
        XCTAssertThrowsError(try second.restore(preview, selectedChartIDs: [2]))
        let backupPreview = try first.previewBackupRestore(data: first.encodeBackup())
        XCTAssertThrowsError(try second.restoreBackup(backupPreview))
        XCTAssertThrowsError(try second.restoreBackup(backupPreview, selectedChartIDs: [2]))
        XCTAssertEqual(try second.allScores().keys.sorted(), [2])
    }

    func testBackupUndoRejectsInterveningPlanEditsAndReopenedHistoryIsRestorable() throws {
        let url = try temporaryURL()
        do {
            let store = try ScoreStore(databaseURL: url)
            let empty = try store.encodeBackup()
            try save(store, id: 1, score: 9_000_000, time: 1)
            try store.setFavorite(chartID: 999999, favorite: true, updatedAt: 1)
            try store.restoreBackup(store.previewBackupRestore(data: empty))
        }
        let reopened = try ScoreStore(databaseURL: url)
        let state = try reopened.readState()
        XCTAssertTrue(state.scores.isEmpty)
        XCTAssertTrue(state.plans.isEmpty)
        XCTAssertEqual(state.history.first?.source, .backupRestore)
        let id = try XCTUnwrap(state.history.first?.id)
        let preview = try reopened.previewRestore(historyID: id)
        try reopened.setFavorite(chartID: 2, favorite: true, updatedAt: 2)
        XCTAssertThrowsError(try reopened.restore(preview))
        try reopened.restore(reopened.previewRestore(historyID: id))
        XCTAssertEqual(try reopened.allPlans().keys.sorted(), [999999])
        XCTAssertEqual(try reopened.allScores()[1]?.value, 9_000_000)
    }

    func testBackupPreservesAllClearStatesAndHistoricalNoteCountWithoutCatalogValidation() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let judgments = Judgments(pure: 999, shinyPure: 999, far: 0, lost: 0)
        let oldChart = Chart(id: 999999, songId: 1, difficulty: .ftr, level: "9", constant: 9,
                             notes: 999, version: "1", variant: nil)
        try store.save(chart: oldChart, score: 10_000_999, judgments: judgments, cleared: true, updatedAt: 1)
        try store.save(chart: chart(2), score: 9_000_000, judgments: nil, cleared: false, updatedAt: 2)
        try store.save(chart: chart(3), score: 9_000_000, judgments: nil, cleared: nil, updatedAt: 3)
        let original = try store.allScores()
        let backup = try store.encodeBackup()
        try store.delete(chartId: 999999)
        try store.restore(store.previewRestore(historyID: XCTUnwrap(store.history().first?.id)))
        XCTAssertEqual(try store.allScores(), original)
        try store.delete(chartId: 999999)
        try store.restoreBackup(store.previewBackupRestore(data: backup))
        XCTAssertEqual(try store.allScores(), original)
        XCTAssertEqual(try store.allScores()[999999]?.judgments, judgments)
        XCTAssertThrowsError(try store.save(chart: chart(999999), score: 10_000_999,
                                            judgments: judgments, cleared: true, updatedAt: 4))
    }

    func testBackupFailureRollsBackScoresPlansHistoryAndPreviewRevision() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        try save(store, id: 2, score: 9_200_000, time: 1)
        try store.setFavorite(chartID: 2, favorite: true, updatedAt: 1)
        let backup = try store.encodeBackup()
        try store.delete(chartId: 2)
        try store.removePlan(chartID: 2)
        try save(store, id: 1, score: 9_000_000, time: 2)
        try store.setFavorite(chartID: 1, favorite: true, updatedAt: 2)
        let before = try store.readState()
        let preview = try store.previewBackupRestore(data: backup)
        let database = try SQLiteDatabase(path: url.path, readOnly: false)
        try database.execute("""
            CREATE TRIGGER fail_plan BEFORE INSERT ON chart_plans BEGIN SELECT RAISE(ABORT, 'fixture failure'); END
            """)
        XCTAssertThrowsError(try store.restoreBackup(preview))
        XCTAssertEqual(try store.readState(), before)
        try database.execute("DROP TRIGGER fail_plan")
        try store.restoreBackup(preview)
        XCTAssertEqual(try store.allScores().keys.sorted(), [2])
        XCTAssertEqual(try store.allPlans().keys.sorted(), [2])
    }

    func testHistoryFailureRollsBackScoresAndRevision() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        try save(store, id: 1, score: 9_000_000, time: 1)
        let preview = try store.previewRestore(historyID: XCTUnwrap(store.history().first?.id))
        let database = try SQLiteDatabase(path: url.path, readOnly: false)
        try database.execute("""
            CREATE TRIGGER fail_write BEFORE INSERT ON scores BEGIN SELECT RAISE(ABORT, 'fixture failure'); END
            """)
        XCTAssertThrowsError(try save(store, id: 2, score: 9_200_000, time: 2))
        XCTAssertEqual(try store.history().count, 1)
        XCTAssertEqual(try store.allScores().count, 1)
        try store.restore(preview)
        XCTAssertTrue(try store.allScores().isEmpty)
    }

    func testBackupRestoreUndoIncludesPlansAndBackupPreviewGuardsPlanChanges() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try save(store, id: 1, score: 9_000_000, time: 1)
        try store.setFavorite(chartID: 1, favorite: true, updatedAt: 1)
        let data = try store.encodeBackup()
        try store.delete(chartId: 1)
        try store.setFavorite(chartID: 1, favorite: false, updatedAt: 2)
        let preview = try store.previewBackupRestore(data: data)
        try store.setFavorite(chartID: 2, favorite: true, updatedAt: 3)
        XCTAssertThrowsError(try store.restoreBackup(preview))
        try store.restoreBackup(store.previewBackupRestore(data: data))
        XCTAssertEqual(try store.allScores()[1]?.value, 9_000_000)
        XCTAssertEqual(try store.allPlans().keys.sorted(), [1])
        let undo = try store.previewRestore(historyID: XCTUnwrap(store.history().first?.id))
        XCTAssertTrue(undo.restoresPlans)
        try store.restore(undo)
        XCTAssertTrue(try store.allScores().isEmpty)
        XCTAssertEqual(try store.allPlans().keys.sorted(), [2])
    }

    func testAndroidV1BackupRestoresPlaysHistoricalClearsAndPlansAndExportsNativeJSON() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let data = Data("""
            {
              "schemaVersion": 1, "exportedAt": 1800000000000,
              "scores": [
                {"chartId": 1, "updatedAt": 1700000000001, "hiddenFromB50": true,
                 "high": {"score": 9980950, "clearType": "L", "pure": 997, "shinyPure": 950, "far": 2, "lost": 1},
                 "bestClear": {"score": 9970950, "clearType": "F", "pure": 994, "shinyPure": 950, "far": 6, "lost": 0}},
                {"chartId": 2, "updatedAt": 2, "hiddenFromB50": false,
                 "high": {"score": 9800000, "clearType": "U"}, "bestClear": {"score": null, "clearType": "P"}},
                {"chartId": 3, "updatedAt": 3, "hiddenFromB50": false,
                 "high": null, "bestClear": {"clearType": "C"}},
                {"chartId": 4, "updatedAt": 4, "hiddenFromB50": false,
                 "high": {"score": 10000010, "clearType": "P"}, "bestClear": {"clearType": "F"}},
                {"chartId": 5, "updatedAt": 5, "hiddenFromB50": false,
                 "high": {"score": 9700000, "clearType": "C"}, "bestClear": {"score": 9600000, "clearType": "L"}}
              ],
              "plans": [
                {"chartId": 1, "updatedAt": 11, "favorite": true, "targetGrade": "EX+"},
                {"chartId": 2, "updatedAt": 12, "favorite": false, "targetScore": 9900000},
                {"chartId": 3, "updatedAt": 13, "favorite": false, "targetRating": 11.25},
                {"chartId": 4, "updatedAt": 14, "favorite": false}
              ]
            }
            """.utf8)
        let preview = try store.previewBackupRestore(data: data)
        let backup = preview.backup
        XCTAssertEqual(backup.schemaVersion, 3)
        XCTAssertEqual(backup.scores.map(\.chartID), [1, 2, 4, 5])
        XCTAssertEqual(backup.historicalClears, [2: HistoricalClear(clearType: .pureMemory),
                                                 3: HistoricalClear(clearType: .clear)])
        XCTAssertEqual(preview.diff.summary.added, 5)
        try store.restoreBackup(preview)
        let state = try store.readState()
        let high = ScorePlay(score: 9_980_950, updatedAt: 1_700_000_000_001, pure: 997, shinyPure: 950,
                             far: 2, lost: 1, clearType: .trackLost)
        let best = ScorePlay(score: 9_970_950, updatedAt: 1_700_000_000_001, pure: 994, shinyPure: 950,
                             far: 6, lost: 0, clearType: .fullRecall)
        XCTAssertEqual(state.records[1]?.highScore, high)
        XCTAssertEqual(state.records[1]?.bestClear, best)
        XCTAssertEqual(state.records[2]?.highScore.clearType, .unknown)
        XCTAssertNil(state.records[2]?.alternateClear)
        XCTAssertNil(state.records[3])
        XCTAssertEqual(state.records[4]?.bestClear.clearType, .pureMemory)
        XCTAssertNil(state.records[5]?.alternateClear)
        XCTAssertEqual(state.historicalClears, backup.historicalClears)
        XCTAssertEqual(state.plans, [
            1: ChartPlan(favorite: true, targetGrade: "EX+", updatedAt: 11),
            2: ChartPlan(targetScore: 9_900_000, updatedAt: 12),
            3: ChartPlan(targetRating: 11.25, updatedAt: 13)
        ])
        XCTAssertEqual(try JSONDecoder().decode(ScoreBackup.self, from: store.encodeBackup()), backup)
    }

    func testAndroidV1RejectsInvalidRowsBeforeAndAfterConversion() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        typealias Object = [String: Any]
        func row(_ high: Object?, _ best: Object?) -> Object {
            ["chartId": 1, "updatedAt": 1, "hiddenFromB50": false,
             "high": high as Any? ?? NSNull(), "bestClear": best as Any? ?? NSNull()]
        }
        let high: Object = ["score": 9_800_000, "clearType": "L"]
        let historical = row(nil, ["clearType": "F"])
        let emptyPlan: Object = ["chartId": 1, "updatedAt": 1, "favorite": false]
        let invalid: [Object] = [
            ["schemaVersion": 2],
            ["format": "other"],
            ["exportedAt": NSNull()],
            ["scores": [row(nil, nil)]],
            ["scores": [row(["clearType": "C"], nil)]],
            ["scores": [row(["score": -1, "clearType": "C"], nil)]],
            ["scores": [row(["score": 9_800_000, "clearType": "P"], nil)]],
            ["scores": [row(["score": 9_800_000, "clearType": "L", "lost": 0], nil)]],
            ["scores": [row(high, ["clearType": "X"])]],
            ["scores": [row(high, ["clearType": "F", "score": 9_900_000])]],
            ["scores": [row(high, ["clearType": "F", "score": 9_700_000, "lost": 1])]],
            ["scores": [row(nil, ["score": -1, "clearType": "C"])]],
            ["scores": [row(nil, ["clearType": "U"])]],
            ["scores": [historical, historical]],
            ["scores": [row(high, nil), historical]],
            ["plans": [emptyPlan, emptyPlan]],
            ["plans": [["chartId": 1, "updatedAt": 1, "favorite": true, "targetGrade": "S"] as Object]],
            ["plans": [["chartId": 1, "updatedAt": 1, "favorite": false, "targetGrade": "EX", "targetScore": 1] as Object]]
        ]
        let base: Object = ["schemaVersion": 1, "exportedAt": 1, "scores": [], "plans": []]
        for fields in invalid {
            let object = base.merging(fields) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try store.decodeBackup(data), "\(fields)")
        }
        var oversized = base
        oversized["plans"] = (0...ScoreBackup.maximumRecords).map {
            ["chartId": $0, "updatedAt": 1, "favorite": false] as Object
        }
        let data = try JSONSerialization.data(withJSONObject: oversized)
        XCTAssertLessThan(data.count, ScoreBackup.maximumBytes)
        XCTAssertThrowsError(try store.decodeBackup(data))
        XCTAssertTrue(try store.history().isEmpty)
    }

    func testBackupRejectsInvalidFormatFutureVersionDuplicateIDsAndInvalidValues() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let original = try store.encodeBackup()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["schemaVersion"] = 4
        XCTAssertThrowsError(try store.decodeBackup(JSONSerialization.data(withJSONObject: object)))
        object["schemaVersion"] = 3
        XCTAssertThrowsError(try store.decodeBackup(JSONSerialization.data(withJSONObject: object)))
        object["schemaVersion"] = 1
        object["format"] = "other"
        XCTAssertThrowsError(try store.decodeBackup(JSONSerialization.data(withJSONObject: object)))
        object["format"] = "dev.chartarchive.arcaea.local-backup"
        let record: [String: Any] = ["chartID": 1, "score": 10, "updatedAt": 0]
        object["scores"] = [record, record]
        XCTAssertThrowsError(try store.decodeBackup(JSONSerialization.data(withJSONObject: object)))
        object["scores"] = [["chartID": 1, "score": -1, "updatedAt": 0]]
        XCTAssertThrowsError(try store.previewBackupRestore(data: JSONSerialization.data(withJSONObject: object)))
        object["scores"] = []
        object["plans"] = [["chartID": 1, "plan": ["favorite": true, "targetScore": 10,
                                                   "targetGrade": "EX", "updatedAt": 0]]]
        XCTAssertThrowsError(try store.decodeBackup(JSONSerialization.data(withJSONObject: object)))
        let plan: [String: Any] = ["chartID": 1, "plan": ["favorite": true, "updatedAt": 0]]
        object["plans"] = [plan, plan]
        XCTAssertThrowsError(try store.decodeBackup(JSONSerialization.data(withJSONObject: object)))
        object["plans"] = []
        object["schemaVersion"] = 2
        let invalidPlays: [[String: Any]] = [
            ["score": 9_970_950, "clearType": "pureMemory"],
            ["score": 10_000_001, "clearType": "pureMemory", "shinyPure": 2],
            ["score": 10_000_010, "clearType": "pureMemory", "pure": 9],
            ["score": 4_999_999, "clearType": "fullRecall"],
            ["score": 9_970_950, "clearType": "fullRecall", "far": 0],
            ["score": 10_000_001, "clearType": "fullRecall", "shinyPure": 1],
            ["score": 9_970_950, "clearType": "fullRecall", "pure": 994, "shinyPure": 951, "far": 6],
            ["score": 9_970_951, "clearType": "fullRecall", "pure": 994, "shinyPure": 950, "lost": 0],
            ["score": 9_970_995, "clearType": "fullRecall", "pure": 994, "lost": 0],
            ["score": 9_970_950, "clearType": "trackLost", "lost": 0],
        ]
        for play in invalidPlays {
            var high = play
            high["chartID"] = 44
            high["updatedAt"] = 1
            high["cleared"] = play["clearType"] as? String != "trackLost"
            object["scores"] = [high]
            XCTAssertThrowsError(try store.previewBackupRestore(data: JSONSerialization.data(withJSONObject: object)), "\(play)")
            var alternate = play
            alternate["updatedAt"] = 1
            object["scores"] = [["chartID": 44, "score": 10_000_999, "updatedAt": 2, "alternateClear": alternate] as [String: Any]]
            XCTAssertThrowsError(try store.previewBackupRestore(data: JSONSerialization.data(withJSONObject: object)), "\(play)")
        }
        object["scores"] = (0...ScoreBackup.maximumRecords).map { ["chartID": $0, "score": 0, "updatedAt": 0] }
        XCTAssertThrowsError(try store.decodeBackup(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try store.decodeBackup(Data(repeating: 32, count: ScoreBackup.maximumBytes + 1)))
        XCTAssertTrue(try store.history().isEmpty)
        let validScores: [(Int, Int?)] = [(9_970_950, 950), (9_975_924, 950), (9_970_951, nil)]
        for (score, shiny) in validScores {
            var play: [String: Any] = ["chartID": 44, "updatedAt": 1, "score": score, "clearType": "fullRecall",
                                       "cleared": true, "pure": 994, "lost": 0]
            if let shiny { play["shinyPure"] = shiny }
            object["scores"] = [play]
            try store.restoreBackup(store.previewBackupRestore(data: JSONSerialization.data(withJSONObject: object)))
            let restored = try XCTUnwrap(store.readState().records[44]?.highScore)
            XCTAssertEqual(restored, ScorePlay(score: score, updatedAt: 1, pure: 994, shinyPure: shiny, lost: 0, clearType: .fullRecall))
        }
    }

    private func save(_ store: ScoreStore, id: Int, score: Int, time: Int64) throws {
        try store.save(chart: chart(id), score: score, judgments: nil, cleared: true,
                       updatedAt: time, historyTimestamp: time)
    }

    private func chart(_ id: Int) -> Chart {
        Chart(id: id, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil)
    }

    private func temporaryURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("scores.db")
    }
}
