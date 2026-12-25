import ArcaeaCore
import Foundation
import XCTest

final class St3ImportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func makeReport(includeClears: Bool = true) async throws -> St3Report {
        let url = directory.appendingPathComponent("fixture")
        do {
            let db = try SQLiteDatabase(path: url.path, readOnly: false)
            try db.execute("CREATE TABLE scores(songId TEXT, songDifficulty INTEGER, score INTEGER, modifier INTEGER, health INTEGER)")
            try db.execute("INSERT INTO scores VALUES ('sayonarahatsukoi', 2, 9500000, 2, -1)")
            if includeClears {
                try db.execute("CREATE TABLE clearTypes(songId TEXT, songDifficulty INTEGER, clearType INTEGER)")
                try db.execute("INSERT INTO clearTypes VALUES ('sayonarahatsukoi', 2, 2), ('ii', 2, 3)")
            }
        }
        let catalog = try CatalogRepository(baselineDatabaseURL: directory.appendingPathComponent("baseline"),
                                            syncRoot: directory.appendingPathComponent("catalog")).loadSnapshot()
        return try await St3Parser.parse(fileURL: url, catalog: catalog)
    }

    func testHigherScoreOnExistingChartCountsAsOneImprovement() async throws {
        let report = try await makeReport(includeClears: false)
        let chart = try XCTUnwrap(report.scores.first?.chart)
        let store = try ScoreStore(databaseURL: directory.appendingPathComponent("workspace"))
        try store.save(chart: chart, score: 9_000_000, judgments: nil, cleared: false, updatedAt: 1)
        let preview = try store.previewSt3Import(report)
        XCTAssertEqual(preview.summary, ScoreChangeSummary(added: 0, modified: 1, deleted: 0))
        XCTAssertEqual(preview.skippedChartCount, 0)
        XCTAssertEqual(try store.readState().scores[chart.id]?.value, 9_000_000)
        try store.commitSt3Import(preview)
        XCTAssertEqual(try store.readState().scores[chart.id]?.value, 9_500_000)
        let repeated = try store.previewSt3Import(report)
        XCTAssertEqual(repeated.summary, ScoreChangeSummary(added: 0, modified: 0, deleted: 0))
        XCTAssertEqual(repeated.skippedChartCount, 1)
    }

    func testPreviewCommitRepeatAndUndoIncludeClearOnlyCharts() async throws {
        let report = try await makeReport()
        let url = directory.appendingPathComponent("workspace")
        let store = try ScoreStore(databaseURL: url)
        let preview = try store.previewSt3Import(report)
        XCTAssertEqual(preview.summary, ScoreChangeSummary(added: 2, modified: 0, deleted: 0))
        XCTAssertTrue(try store.history().isEmpty)
        XCTAssertTrue(try store.readState().historicalClears.isEmpty)
        try store.commitSt3Import(preview)
        let committed = try ScoreStore(databaseURL: url).readState()
        XCTAssertEqual(committed.records[26]?.highScore.clearType, .trackLost)
        XCTAssertEqual(committed.scores[26]?.value, 9_500_000)
        XCTAssertNil(committed.scores[368])
        XCTAssertEqual(committed.historicalClears[26]?.clearType, .fullRecall)
        XCTAssertEqual(committed.historicalClears[368]?.clearType, .pureMemory)
        XCTAssertEqual(committed.history.map(\.source), [.st3Import])
        let repeated = try store.previewSt3Import(report)
        XCTAssertEqual(repeated.skippedChartCount, 2)
        try store.commitSt3Import(repeated)
        XCTAssertEqual(try store.readState(), committed)
        let undo = try store.previewRestore(historyID: XCTUnwrap(committed.history.first?.id))
        XCTAssertEqual(undo.diff.summary.deleted, 2)
        try store.restore(undo)
        XCTAssertTrue(try store.allScores().isEmpty)
        XCTAssertTrue(try store.readState().historicalClears.isEmpty)
    }

    func testCommitRollsBackOnFailureAndRejectsChangedScores() async throws {
        let report = try await makeReport()
        let url = directory.appendingPathComponent("workspace")
        let store = try ScoreStore(databaseURL: url)
        let preview = try store.previewSt3Import(report)
        let db = try SQLiteDatabase(path: url.path, readOnly: false)
        try db.execute("CREATE TRIGGER reject_clear BEFORE INSERT ON historical_clears BEGIN SELECT RAISE(ABORT, 'test rollback'); END")
        XCTAssertThrowsError(try store.commitSt3Import(preview))
        XCTAssertTrue(try store.readState().scores.isEmpty)
        XCTAssertTrue(try store.history().isEmpty)
        try db.execute("DROP TRIGGER reject_clear")
        let chart = try XCTUnwrap(report.scores.first?.chart)
        try store.save(chart: chart, score: 9_600_000, judgments: nil, cleared: true, updatedAt: 1)
        XCTAssertThrowsError(try store.commitSt3Import(preview)) { error in
            guard let storeError = error as? ScoreStore.StoreError, case .stalePreview = storeError else {
                return XCTFail("Expected stale preview, got \(error)")
            }
        }
        let updated = try store.previewSt3Import(report)
        XCTAssertEqual(updated.summary, ScoreChangeSummary(added: 1, modified: 1, deleted: 0))
        try store.commitSt3Import(updated)
        let state = try store.readState()
        XCTAssertEqual(state.records[chart.id]?.score, 9_600_000)
        XCTAssertEqual(state.records[chart.id]?.highScore.clearType, .clear)
        XCTAssertEqual(state.historicalClears[chart.id]?.clearType, .fullRecall)
        XCTAssertEqual(state.history.map(\.source), [.st3Import, .manual])
    }
}
