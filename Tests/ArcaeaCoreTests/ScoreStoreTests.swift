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

    func testNewDatabaseUsesVersionSevenAndWAL() throws {
        let url = try temporaryDatabaseURL()
        _ = try ScoreStore(databaseURL: url)
        let database = try SQLiteDatabase(path: url.path, readOnly: true)
        XCTAssertEqual(try database.userVersion, 7)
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
        XCTAssertEqual(try database.userVersion, 7)
        XCTAssertEqual(try database.query("SELECT pure FROM scores") { $0.int("pure") }, [100])
        let judgments = Judgments(pure: 100, shinyPure: 100, far: 0, lost: 0)
        try store.save(chart: makeChart(id: 1), score: 10_000_100, judgments: judgments, cleared: true, updatedAt: 6_000_000_000)
        XCTAssertEqual(try store.allScores()[1]?.judgments, judgments)
    }

    func testRefusesToDowngradeNewerDatabase() throws {
        let url = try temporaryDatabaseURL()
        let database = try SQLiteDatabase(path: url.path, readOnly: false)
        try database.execute("PRAGMA user_version = 8")

        XCTAssertThrowsError(try ScoreStore(databaseURL: url))
        XCTAssertEqual(try database.userVersion, 8)
    }

    func testEveryLegacyVersionMigratesWithoutRecreatingVersionFourTables() throws {
        for version in 0...6 {
            let url = try temporaryDatabaseURL()
            let database = try SQLiteDatabase(path: url.path, readOnly: false)
            try database.execute("""
                CREATE TABLE scores (chart_id INTEGER PRIMARY KEY, score INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                    pure INTEGER, shiny_pure INTEGER, far INTEGER, lost INTEGER, cleared INTEGER)
                """)
            try database.execute("INSERT INTO scores VALUES (999999, 10000100, 5000000000, 100, NULL, NULL, NULL, NULL)")
            if version >= 4 {
                try database.execute("""
                    CREATE TABLE chart_plans (chart_id INTEGER PRIMARY KEY, favorite INTEGER NOT NULL,
                        target_score INTEGER, target_grade TEXT, target_rating REAL, updated_at INTEGER NOT NULL)
                    """)
                try database.execute("INSERT INTO chart_plans VALUES (999999, 1, NULL, 'EX+', NULL, 42)")
                try database.execute("""
                    CREATE TABLE score_history (id INTEGER PRIMARY KEY AUTOINCREMENT, created_at INTEGER NOT NULL,
                        source TEXT NOT NULL, added INTEGER NOT NULL, modified INTEGER NOT NULL, deleted INTEGER NOT NULL,
                        includes_plans INTEGER NOT NULL, snapshot TEXT NOT NULL)
                    """)
                try database.execute("""
                    INSERT INTO score_history VALUES (7, 5, 'manual', 1, 0, 0, 0, '{"scores":[]}')
                    """)
                try database.execute("""
                    CREATE TABLE local_state (id INTEGER PRIMARY KEY, database_id TEXT NOT NULL,
                        score_revision INTEGER NOT NULL, state_revision INTEGER NOT NULL)
                    """)
                try database.execute("INSERT INTO local_state VALUES (1, 'preserved-database', 8, 9)")
                try database.execute("CREATE INDEX fixture_plan_index ON chart_plans(updated_at)")
            }
            let receiptID = UUID()
            let frozenDigest = "836a7739b3408ed94ae75ab3da8e65873ef5567235011671b1f4449fb996c90b"
            if version >= 5 {
                try database.execute("ALTER TABLE local_state ADD COLUMN practice_epoch INTEGER NOT NULL DEFAULT 0")
                try database.execute("CREATE TABLE practice_sync_baselines (identity TEXT PRIMARY KEY, generation INTEGER NOT NULL, baseline TEXT NOT NULL)")
                try database.execute("INSERT INTO practice_sync_baselines VALUES ('other-profile', 4, 'retained')")
                try database.execute("CREATE TABLE batch_score_receipts (id TEXT PRIMARY KEY, content_fingerprint TEXT NOT NULL, receipt TEXT NOT NULL)")
                let receipt = """
                    {"id":"\(receiptID.uuidString)","contentFingerprint":"\(frozenDigest)","committedAt":10,"summary":{"added":1,"modified":0,"deleted":0}}
                    """
                try database.execute("INSERT INTO batch_score_receipts VALUES (?, ?, ?)", bindings: [.text(receiptID.uuidString), .text(frozenDigest), .text(receipt)])
            }
            if version == 6 {
                try database.execute("ALTER TABLE scores ADD COLUMN clear_type TEXT")
                try database.execute("ALTER TABLE scores ADD COLUMN alternate_clear TEXT")
            }
            try database.execute("PRAGMA user_version = \(version)")
            let store = try ScoreStore(databaseURL: url)
            XCTAssertEqual(try database.userVersion, 7)
            XCTAssertEqual(try store.decodeBackup(store.encodeBackup()).scores,
                           [ScoreRecord(chartID: 999999, score: 10_000_100, updatedAt: 5_000_000_000, pure: 100)])
            if version >= 4 {
                XCTAssertEqual(try store.allPlans()[999999], ChartPlan(favorite: true, targetGrade: "EX+", updatedAt: 42))
                XCTAssertEqual(try store.history().first?.id, 7)
                XCTAssertEqual(try store.historyDetail(id: 7).scores, [])
                XCTAssertEqual(try database.query("SELECT database_id FROM local_state") { $0.string("database_id") }, ["preserved-database"])
                XCTAssertEqual(try database.query("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'fixture_plan_index'") { $0.string("name") }, ["fixture_plan_index"])
            }
            if version >= 5 {
                let old = ScoreRecord(chartID: 1, score: 9_900_000, updatedAt: 2)
                let repeated = try store.commitBatch(id: receiptID, contentFingerprint: frozenDigest,
                                                     candidates: [BatchScoreCandidate(chart: makeChart(id: 1), record: old)])
                XCTAssertTrue(repeated.alreadyCommitted)
                XCTAssertNil(repeated.snapshot.records[1])
                XCTAssertEqual(try database.query("SELECT baseline FROM practice_sync_baselines") { $0.string("baseline") }, ["retained"])
            }
            XCTAssertNil(try store.batchReceipt(id: UUID()))
            XCTAssertNil(try store.readPracticeSyncState(identity: PracticeSyncIdentity(profileID: "profile", mode: .standard)).baseline)
        }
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
