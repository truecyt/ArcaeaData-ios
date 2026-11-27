import Foundation

/// A synchronous store. Use each instance on a single caller-controlled executor.
public final class ScoreStore {
    public enum StoreError: LocalizedError {
        case unsupportedSchema(Int32)
        case incompatibleSchema
        case couldNotEnableWAL
        case invalidStoredScore
        case invalidChartNotes
        case scoreOutOfRange(maximum: Int)
        case inconsistentJudgments

        public var errorDescription: String? {
            switch self {
            case let .unsupportedSchema(version):
                return "Unsupported scores database version: \(version)."
            case .incompatibleSchema:
                return "The scores database has an incompatible schema."
            case .couldNotEnableWAL:
                return "Could not enable WAL for the scores database."
            case .invalidStoredScore:
                return "The scores database contains an invalid record."
            case .invalidChartNotes:
                return "The chart has an invalid note count."
            case let .scoreOutOfRange(maximum):
                return "Score must be between 0 and \(maximum)."
            case .inconsistentJudgments:
                return "The judgments do not match the score."
            }
        }
    }

    private static let schemaVersion: Int32 = 3
    private static let initializationLock = NSLock()
    private let database: SQLiteDatabase

    public init(databaseURL: URL) throws {
        Self.initializationLock.lock()
        defer { Self.initializationLock.unlock() }

        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        database = try SQLiteDatabase(path: databaseURL.path, readOnly: false)
        try database.execute("PRAGMA busy_timeout = 5000")

        let version = try database.userVersion
        guard (0...Self.schemaVersion).contains(version) else { throw StoreError.unsupportedSchema(version) }
        let modes = try database.query("PRAGMA journal_mode = WAL") { $0.string("journal_mode") }
        guard modes == ["wal"] else { throw StoreError.couldNotEnableWAL }
        try Self.migrate(database)
    }

    public func allScores() throws -> [Int: LocalScore] {
        let scores = try database.query("""
            SELECT chart_id, score, updated_at, pure, shiny_pure, far, lost, cleared FROM scores
            """) { row -> (Int, LocalScore) in
            guard let chartID = row.int("chart_id"),
                  let value = row.int("score"), value >= 0,
                  let updatedAt = row.int64("updated_at") else {
                throw StoreError.invalidStoredScore
            }

            let judgments: Judgments?
            if let pure = row.int("pure"), let shinyPure = row.int("shiny_pure"),
               let far = row.int("far"), let lost = row.int("lost") {
                guard pure >= 0, shinyPure >= 0, shinyPure <= pure, far >= 0, lost >= 0 else {
                    throw StoreError.invalidStoredScore
                }
                judgments = Judgments(pure: pure, shinyPure: shinyPure, far: far, lost: lost)
            } else {
                judgments = nil
            }

            let cleared: Bool?
            switch row.int64("cleared") {
            case 0: cleared = false
            case 1: cleared = true
            case nil: cleared = nil
            default: throw StoreError.invalidStoredScore
            }

            return (chartID, LocalScore(value: value, judgments: judgments, cleared: cleared, updatedAt: updatedAt))
        }
        return Dictionary(uniqueKeysWithValues: scores)
    }

    public func save(chart: Chart, score: Int, judgments: Judgments?, cleared: Bool?, updatedAt: Int64) throws {
        let (maximum, overflow) = 10_000_000.addingReportingOverflow(chart.notes)
        guard chart.notes > 0, !overflow else { throw StoreError.invalidChartNotes }
        guard (0...maximum).contains(score) else { throw StoreError.scoreOutOfRange(maximum: maximum) }
        if let judgments,
           JudgmentRange.from(notes: chart.notes, far: judgments.far, lost: judgments.lost)?.fromScore(score) != judgments {
            throw StoreError.inconsistentJudgments
        }

        try database.execute("""
            INSERT OR REPLACE INTO scores (chart_id, score, updated_at, pure, shiny_pure, far, lost, cleared)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, bindings: [
                .integer(Int64(chart.id)), .integer(Int64(score)), .integer(updatedAt),
                Self.binding(judgments?.pure), Self.binding(judgments?.shinyPure),
                Self.binding(judgments?.far), Self.binding(judgments?.lost),
                cleared.map { .integer($0 ? 1 : 0) } ?? .null,
            ])
    }

    public func delete(chartId: Int) throws {
        try database.execute("DELETE FROM scores WHERE chart_id = ?", bindings: [.integer(Int64(chartId))])
    }

    private static func binding(_ value: Int?) -> SQLiteValue {
        value.map { .integer(Int64($0)) } ?? .null
    }

    private static func migrate(_ database: SQLiteDatabase) throws {
        // Reserve the database writer lock before reading the version and column list.
        try database.execute("BEGIN IMMEDIATE")
        do {
            let version = try database.userVersion
            guard (0...schemaVersion).contains(version) else { throw StoreError.unsupportedSchema(version) }
            let columns = try database.query("PRAGMA table_info(scores)") { row in
                (name: row.string("name") ?? "", type: row.string("type")?.uppercased(), primaryKey: row.int("pk"))
            }
            let expected = ["chart_id", "score", "updated_at", "pure", "shiny_pure", "far", "lost", "cleared"]
            let names = Set(columns.map { $0.name })
            if columns.isEmpty, version == 0 {
                try database.execute("""
                    CREATE TABLE scores (
                        chart_id INTEGER PRIMARY KEY,
                        score INTEGER NOT NULL CHECK (score >= 0),
                        updated_at INTEGER NOT NULL,
                        pure INTEGER,
                        shiny_pure INTEGER,
                        far INTEGER,
                        lost INTEGER,
                        cleared INTEGER DEFAULT 1
                    );
                    """)
            } else {
                let required = version == schemaVersion ? expected : Array(expected.prefix(3))
                guard names.isSuperset(of: required),
                      columns.filter({ $0.primaryKey != 0 }).map({ $0.name }) == ["chart_id"],
                      columns.filter({ expected.contains($0.name) }).allSatisfy({ $0.type == "INTEGER" }) else {
                    throw StoreError.incompatibleSchema
                }
                for name in expected.dropFirst(3) where !names.contains(name) {
                    if name == "cleared" {
                        try database.execute("ALTER TABLE scores ADD COLUMN cleared INTEGER DEFAULT 1")
                        // The new default applies to future inserts. Legacy rows have unknown status.
                        try database.execute("UPDATE scores SET cleared = NULL")
                    } else {
                        try database.execute("ALTER TABLE scores ADD COLUMN \(name) INTEGER")
                    }
                }
            }
            if version < schemaVersion { try database.execute("PRAGMA user_version = 3") }
            try database.execute("COMMIT")
        } catch {
            try? database.execute("ROLLBACK")
            throw error
        }
    }
}
