import Foundation
import XCTest
@testable import ArcaeaCore

final class SQLiteDatabaseTests: XCTestCase {
    func testReadWriteAndNullBindings() throws {
        let db = try SQLiteDatabase(path: ":memory:", readOnly: false)
        try db.execute("CREATE TABLE values_test (id INTEGER, measurement REAL, label TEXT, absent INTEGER, zero INTEGER)")
        try db.execute(
            "INSERT INTO values_test VALUES (?, ?, ?, ?, ?)",
            bindings: [.integer(5_000_000_000), .real(12.5), .text("曲名\u{0}🎵"), .null, .integer(0)]
        )

        let count = try db.query("SELECT * FROM values_test WHERE id = ?", bindings: [.integer(5_000_000_000)]) { row in
            XCTAssertEqual(row.int64("id"), 5_000_000_000)
            XCTAssertEqual(row.double("measurement"), 12.5)
            XCTAssertEqual(row.string("label"), "曲名\u{0}🎵")
            XCTAssertNil(row.int("absent"))
            XCTAssertNil(row.double("absent"))
            XCTAssertNil(row.string("absent"))
            XCTAssertEqual(row.int("zero"), 0)
        }.count
        XCTAssertEqual(count, 1)
    }

    func testReadOnlyRejectsWrites() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let db = try SQLiteDatabase(path: url.path, readOnly: false)
            try db.execute("CREATE TABLE scores (value INTEGER)")
        }

        let db = try SQLiteDatabase(path: url.path, readOnly: true)
        XCTAssertThrowsError(try db.execute("INSERT INTO scores VALUES (0)")) { error in
            XCTAssertTrue(error is SQLiteError)
        }
    }

    func testQuickCheckPassesOnValidDBAndFailsOnCorruptFile() throws {
        let valid = try SQLiteDatabase(path: ":memory:", readOnly: false)
        try valid.execute("CREATE TABLE scores (value INTEGER)")
        XCTAssertTrue(try valid.quickCheck())

        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0xDB, count: 512).write(to: url)
        do {
            let db = try SQLiteDatabase(path: url.path, readOnly: true)
            let passesCheck = try db.quickCheck()
            XCTAssertFalse(passesCheck)
        } catch {
            XCTAssertTrue(error is SQLiteError)
        }
    }

    func testTransactionRollsBackWhenBodyThrows() throws {
        let db = try SQLiteDatabase(path: ":memory:", readOnly: false)
        try db.execute("CREATE TABLE scores (value INTEGER UNIQUE)")
        XCTAssertThrowsError(try db.transaction {
            try db.execute("INSERT INTO scores VALUES (1)")
            try db.execute("INSERT INTO scores VALUES (1)")
        })
        XCTAssertEqual(try db.query("SELECT value FROM scores") { $0.int("value") }, [])

        try db.transaction {
            try db.execute("INSERT INTO scores VALUES (2)")
        }
        XCTAssertEqual(try db.query("SELECT value FROM scores") { $0.int("value") }, [2])
    }

    func testParameterCountMustMatch() throws {
        let db = try SQLiteDatabase(path: ":memory:", readOnly: false)
        XCTAssertThrowsError(try db.query("SELECT ? AS value") { $0.int("value") }) { error in
            XCTAssertTrue(error is SQLiteError)
        }
        XCTAssertThrowsError(try db.execute("SELECT 1", bindings: [.null]))
    }

    func testUserVersionReadsCurrentValue() throws {
        let db = try SQLiteDatabase(path: ":memory:", readOnly: false)
        XCTAssertEqual(try db.userVersion, 0)
        try db.execute("PRAGMA user_version = 3")
        XCTAssertEqual(try db.userVersion, 3)
    }

    func testPackPaletteHashIsStable() {
        let expected: [(String, UInt32, UInt32)] = [
            ("", 0x34255A, 0xC4ABFF),
            ("a", 0x1F4664, 0x85DCFF),
            ("b", 0x572B50, 0xFFADD2),
            ("c", 0x215055, 0x95E4CE),
            ("d", 0x53364A, 0xE8B3A1),
            ("e", 0x2D3965, 0xB1B9FF),
            ("🎵", 0x2D3965, 0xB1B9FF),
            ("Arcaea", 0x215055, 0x95E4CE),
            ("Final Verdict", 0x1F4664, 0x85DCFF),
        ]
        for (pack, gradient, accent) in expected {
            let actual = PackPalette.colors(for: pack)
            XCTAssertEqual(actual.gradientHex, gradient, pack)
            XCTAssertEqual(actual.accentHex, accent, pack)
        }
    }

    private func temporaryDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
    }
}
