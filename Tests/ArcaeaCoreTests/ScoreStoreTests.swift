import Foundation
import XCTest
@testable import ArcaeaCore

final class ScoreStoreTests: XCTestCase {
    func testSaveValidatesScoreRangeAndJudgmentConsistency() throws {
        let databaseURL = try temporaryDatabaseURL()
        let store = try ScoreStore(databaseURL: databaseURL)
        let chart = makeChart(id: 1)
        let judgments = Judgments(pure: 100, shinyPure: 7, far: 0, lost: 0)

        try store.save(chart: chart, score: 10_000_007, judgments: judgments, cleared: true, updatedAt: 100)
        XCTAssertThrowsError(try store.save(chart: chart, score: -1, judgments: nil, cleared: nil, updatedAt: 200))
        XCTAssertThrowsError(try store.save(chart: chart, score: 10_000_101, judgments: nil, cleared: nil, updatedAt: 200))
        XCTAssertThrowsError(try store.save(chart: chart, score: 10_000_008, judgments: judgments, cleared: nil, updatedAt: 200))
        XCTAssertEqual(try store.allScores()[chart.id], LocalScore(
            value: 10_000_007, judgments: judgments, cleared: true, updatedAt: 100
        ))

        try store.save(chart: chart, score: 10_000_100, judgments: nil, cleared: nil, updatedAt: 300)
        XCTAssertEqual(try store.allScores(), [chart.id: LocalScore(
            value: 10_000_100, judgments: nil, cleared: nil, updatedAt: 300
        )])
    }

    func testRejectsInvalidChartNoteCountsWithoutOverflow() throws {
        let store = try ScoreStore(databaseURL: temporaryDatabaseURL())
        for notes in [-1, 0, Int.max] {
            let chart = makeChart(id: 1, notes: notes)
            XCTAssertThrowsError(try store.save(chart: chart, score: 0, judgments: nil, cleared: nil, updatedAt: 0))
        }
        XCTAssertTrue(try store.allScores().isEmpty)
    }

    func testThreeStateClearedRoundTrip() throws {
        let databaseURL = try temporaryDatabaseURL()
        do {
            let store = try ScoreStore(databaseURL: databaseURL)
            try store.save(chart: makeChart(id: 1), score: 0, judgments: nil, cleared: true, updatedAt: 100)
            try store.save(chart: makeChart(id: 2), score: 0, judgments: nil, cleared: false, updatedAt: 200)
            try store.save(chart: makeChart(id: 3), score: 0, judgments: nil, cleared: nil, updatedAt: 300)
        }

        let store = try ScoreStore(databaseURL: databaseURL)
        XCTAssertEqual(try store.allScores(), [
            1: LocalScore(value: 0, judgments: nil, cleared: true, updatedAt: 100),
            2: LocalScore(value: 0, judgments: nil, cleared: false, updatedAt: 200),
            3: LocalScore(value: 0, judgments: nil, cleared: nil, updatedAt: 300),
        ])
    }

    func testDeleteSingleChartPreservesOtherDifficultyOfSameSong() throws {
        let databaseURL = try temporaryDatabaseURL()
        let store = try ScoreStore(databaseURL: databaseURL)
        let otherConnection = try ScoreStore(databaseURL: databaseURL)
        let first = makeChart(id: 1, difficulty: .ftr)
        let second = makeChart(id: 2, difficulty: .byd)
        try store.save(chart: first, score: 9_000_000, judgments: nil, cleared: true, updatedAt: 100)
        try otherConnection.save(chart: second, score: 9_100_000, judgments: nil, cleared: true, updatedAt: 200)

        try store.delete(chartId: first.id)

        XCTAssertEqual(try otherConnection.allScores(), [
            second.id: LocalScore(value: 9_100_000, judgments: nil, cleared: true, updatedAt: 200),
        ])
    }

    func testNewDatabaseUsesVersionThreeAndWAL() throws {
        let url = try temporaryDatabaseURL()
        _ = try ScoreStore(databaseURL: url)
        let database = try SQLiteDatabase(path: url.path, readOnly: true)
        XCTAssertEqual(try database.userVersion, 3)
        XCTAssertEqual(try database.query("PRAGMA journal_mode") { $0.string("journal_mode") }, ["wal"])
    }

    func testMigratesCompatibleTableWithoutInferringMissingValues() throws {
        let url = try temporaryDatabaseURL()
        let database = try SQLiteDatabase(path: url.path, readOnly: false)
        try database.execute("""
            CREATE TABLE scores (
                chart_id INTEGER PRIMARY KEY, score INTEGER NOT NULL CHECK (score >= 0),
                updated_at INTEGER NOT NULL, pure INTEGER
            )
            """)
        try database.execute("INSERT INTO scores VALUES (1, 10000100, 5000000000, 100)")
        try database.execute("PRAGMA user_version = 2")

        let store = try ScoreStore(databaseURL: url)
        XCTAssertEqual(try store.allScores(), [
            1: LocalScore(value: 10_000_100, judgments: nil, cleared: nil, updatedAt: 5_000_000_000),
        ])
        XCTAssertEqual(try database.userVersion, 3)
        XCTAssertEqual(try database.query("SELECT pure FROM scores") { $0.int("pure") }, [100])
        let judgments = Judgments(pure: 100, shinyPure: 100, far: 0, lost: 0)
        try store.save(chart: makeChart(id: 1), score: 10_000_100, judgments: judgments, cleared: true, updatedAt: 6_000_000_000)
        XCTAssertEqual(try store.allScores()[1]?.judgments, judgments)
    }

    func testRefusesToDowngradeNewerDatabase() throws {
        let url = try temporaryDatabaseURL()
        let database = try SQLiteDatabase(path: url.path, readOnly: false)
        try database.execute("PRAGMA user_version = 4")

        XCTAssertThrowsError(try ScoreStore(databaseURL: url))
        XCTAssertEqual(try database.userVersion, 4)
    }

    private func temporaryDatabaseURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("scores.db")
    }

    private func makeChart(id: Int, difficulty: Difficulty = .ftr, notes: Int = 100) -> Chart {
        Chart(id: id, songId: 7, difficulty: difficulty, level: "9", constant: 9.0, notes: notes, version: "1.0", variant: nil)
    }
}
