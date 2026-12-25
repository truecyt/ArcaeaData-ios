@testable import ArcaeaCore
import Foundation
import XCTest

final class St3ParserTests: XCTestCase {
    private let scores = """
        CREATE TABLE scores(songId TEXT, songDifficulty INTEGER, score INTEGER, perfectCount INTEGER,
        shinyPerfectCount INTEGER, nearCount INTEGER, missCount INTEGER, modifier INTEGER, health INTEGER)
        """
    private let clears = "CREATE TABLE clearTypes(songId TEXT, songDifficulty INTEGER, clearType INTEGER)"

    private var catalog: CatalogSnapshot {
        let chart = Chart(id: 19, songId: 4, difficulty: .ftr, level: "9", constant: 9.1, notes: 100, version: "1", variant: nil)
        let song = Song(id: 4, title: " ͟͝͞Ⅱ́̕ ", artist: "Artist", pack: "  Test Pack ", charts: [chart])
        let web = """
            {"songs":[{"songId":"fixture","title":"͟͝͞Ⅱ́̕","pack":"Test Pack","charts":[
            {"id":"synthetic-chart","difficulty":"Future","ratingClass":2,"sequence":528}]}]}
            """
        return CatalogSnapshot(songs: [song], covers: .empty, version: "1", synced: true, publishedAt: nil,
                               webCatalogData: Data(web.utf8))
    }

    private func database(_ statements: [String], initial: Data? = nil) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try initial?.write(to: url)
        do {
            let connection = try SQLiteDatabase(path: url.path, readOnly: false)
            for sql in statements { try connection.execute(sql) }
        }
        return try Data(contentsOf: url)
    }

    func testPageOneHeaderAndTableLeafOverflowWithReservedBytes() async throws {
        var empty = try database(["PRAGMA page_size = 512", "PRAGMA auto_vacuum = NONE", "PRAGMA user_version = 1"])
        guard empty.count == 512 else { return XCTFail("Expected a single empty schema page") }
        XCTAssertEqual(empty[100], 0x0D)
        // Reserve 16 bytes and move the empty page's cell-content boundary to U = 496.
        empty[20] = 16
        empty[105] = 0x01
        empty[106] = 0xF0

        // X = 461, M = 37, overflow capacity = 492. The record adds 18 bytes to the BLOB.
        // Put every projected column after the padding so a broken chain loses the actual score.
        for (payload, local, pages) in [(461, 461, 2), (462, 37, 3), (1068, 84, 4), (1449, 37, 5)] {
            let data = try database([
                "CREATE TABLE scores(pad BLOB, songId TEXT, songDifficulty INTEGER, score INTEGER)",
                "INSERT INTO scores VALUES (zeroblob(\(payload - 18)), 'fixture', 2, 9500000)"
            ], initial: empty)
            XCTAssertEqual(data[20], 16)
            XCTAssertEqual(data[100], 0x0D)
            XCTAssertEqual(data.count, pages * 512)
            XCTAssertEqual(data[512], 0x0D)
            let cellOffset = Int(data[520]) * 256 + Int(data[521])
            // Two-byte payload size, one-byte rowid and an optional overflow pointer.
            XCTAssertEqual(496 - cellOffset, 3 + local + (pages > 2 ? 4 : 0))
            let report = try await St3Parser.parse(data: data, catalog: catalog)
            XCTAssertEqual(report.scores.map(\.chart.id), [19])
            XCTAssertEqual(report.scores.map(\.play.score), [9_500_000])
            XCTAssertTrue(report.issues.isEmpty)
        }
    }

    func testRealSchemaKeepsGaugeResultsSeparateFromEveryHistoricalClearType() async throws {
        let data = try database([scores, clears, """
            INSERT INTO scores VALUES
            ('fixture',2,9900080,99,80,0,1,0,69), ('fixture',2,9900080,99,80,0,1,0,70),
            ('fixture',2,9950085,99,85,1,0,1,69), ('fixture',2,9950085,99,85,1,0,1,70),
            ('fixture',2,10000050,100,50,0,0,2,-1), ('fixture',2,9900080,99,80,0,1,2,0),
            ('fixture',2,10000050,100,50,0,0,2,1), ('fixture',2,9950000,99,NULL,1,0,2,1),
            ('fixture',2,10000050,100,50,0,0,3,100), ('fixture',2,10000050,100,50,0,0,0,NULL)
            """, """
            INSERT INTO clearTypes VALUES ('fixture',2,0),('fixture',2,1),('fixture',2,2),
            ('fixture',2,3),('fixture',2,4),('fixture',2,5)
            """])
        let report = try await St3Parser.parse(data: data, catalog: catalog)
        XCTAssertEqual(report.scoreCount, 10)
        XCTAssertEqual(report.clearCount, 6)
        XCTAssertEqual(report.scores.map(\.play.clearType), [.trackLost, .clear, .trackLost, .fullRecall, .trackLost,
                                                            .trackLost, .pureMemory, .fullRecall, .unknown, .unknown])
        XCTAssertEqual(report.clears.map(\.clearType), [.trackLost, .clear, .fullRecall, .pureMemory, .clear, .clear])
        XCTAssertEqual(report.scores.first?.play.localScore.judgments, Judgments(pure: 99, shinyPure: 80, far: 0, lost: 1))
        XCTAssertEqual(Set(report.scores.map(\.chart.id)), [19])
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testAliasesUnmatchedRowsAndInvalidDetails() async throws {
        let data = try database([
            "CREATE TABLE scores(songId TEXT, difficulty INTEGER, score INTEGER, pure INTEGER, shinyPure INTEGER, far INTEGER, lost INTEGER)",
            "INSERT INTO scores VALUES ('fixture','Future',9900080,99,80,0,1),('fixture',2,8000000,100,80,2,0),('fixture',2,10000101,NULL,NULL,NULL,NULL)",
            "CREATE TABLE cleartypes(songId TEXT, ratingClass INTEGER, clearType INTEGER)",
            "INSERT INTO cleartypes VALUES (' fixture ',2,3),('not-in-catalog',2,3),('fixture',2,88)"
        ])
        let report = try await St3Parser.parse(data: data, catalog: catalog)
        XCTAssertEqual(report.scores.first?.play.clearType, .unknown)
        XCTAssertEqual(report.scores.first?.play.shinyPure, 80)
        XCTAssertNil(report.scores.last?.play.pure)
        XCTAssertEqual(report.clears.map(\.chart.id), [19])
        XCTAssertEqual(report.unmatchedCount, 1)
        XCTAssertEqual(report.invalidCount, 2)
        XCTAssertEqual(report.issues.count, 4)
    }

    func testBundledKeysResolveVariantsInscribedAndWhitespaceTitles() throws {
        let store = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: store) }
        let snapshot = try CatalogRepository(baselineDatabaseURL: store.appendingPathComponent("catalog"),
                                             syncRoot: store.appendingPathComponent("packages")).loadSnapshot()
        let index = try St3ChartIndex(catalog: snapshot)
        XCTAssertEqual(index.chart(songID: "ii", ratingClass: 2)?.id, 368)
        XCTAssertEqual(index.chart(songID: "last", ratingClass: 3)?.id, 316)
        XCTAssertEqual(index.chart(songID: "lasteternity", ratingClass: 3)?.id, 314)
        XCTAssertEqual(index.chart(songID: "dreadarea", ratingClass: 3)?.difficulty, .ins)
        XCTAssertNil(index.chart(songID: "sayonarahatsukoi", ratingClass: 3))
    }

    func testClearOnlySchemaAndScoreOnlySchema() async throws {
        let clearOnly = try database([clears, "INSERT INTO clearTypes VALUES ('fixture',2,3)"])
        let clearReport = try await St3Parser.parse(data: clearOnly, catalog: catalog)
        XCTAssertEqual(clearReport.clears.first?.clearType, .pureMemory)
        XCTAssertTrue(clearReport.scores.isEmpty)
        let scoreOnly = try database(["CREATE TABLE scores(songId TEXT, ratingClass INTEGER, score INTEGER)",
                                      "INSERT INTO scores VALUES ('fixture',2,9000000)"])
        let scoreReport = try await St3Parser.parse(data: scoreOnly, catalog: catalog)
        XCTAssertEqual(scoreReport.scores.first?.play.clearType, .unknown)
        XCTAssertTrue(scoreReport.clears.isEmpty)
    }

    func testRejectsInvalidMagicMissingSchemaAndEmptyTables() async throws {
        let cases: [(Data, St3Error)] = [
            (Data(), .invalidHeader), (Data("SQLite format 3x".utf8), .invalidHeader),
            (try database(["CREATE TABLE unrelated(id INTEGER)"]), .missingTables),
            (try database(["CREATE TABLE unrelated(id INTEGER)", "CREATE VIEW scores AS SELECT id FROM unrelated"]), .missingTables),
            (try database(["CREATE TABLE scores(songId TEXT, score INTEGER)"]), .invalidColumns("scores")),
            (try database([scores, clears]), .empty)
        ]
        for (data, expected) in cases {
            do {
                _ = try await St3Parser.parse(data: data, catalog: catalog)
                XCTFail("Expected \(expected)")
            } catch { XCTAssertEqual(error as? St3Error, expected) }
        }
    }

    func testRejectsOversizedFileBeforeReadingBody() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(St3Parser.maximumBytes + 1))
        try handle.close()
        do {
            _ = try await St3Parser.parse(fileURL: url, catalog: catalog)
            XCTFail("Expected file size rejection")
        } catch { XCTAssertEqual(error as? St3Error, .tooLarge) }
    }
}
