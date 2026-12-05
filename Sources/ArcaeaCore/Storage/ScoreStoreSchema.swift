import Foundation

enum ScoreStoreSchema {
    static let version: Int32 = 7

    static func migrate(_ database: SQLiteDatabase) throws {
        try database.transaction(immediate: true) {
            let currentVersion = try database.userVersion
            guard (0...version).contains(currentVersion) else { throw ScoreStore.StoreError.unsupportedSchema(currentVersion) }
            let columns = try database.query("PRAGMA table_info(scores)") { row in
                (name: row.string("name") ?? "", type: row.string("type")?.uppercased(), primaryKey: row.int("pk"))
            }
            let expected = ["chart_id", "score", "updated_at", "pure", "shiny_pure", "far", "lost", "cleared"]
            let names = Set(columns.map { $0.name })
            if columns.isEmpty, currentVersion == 0 {
                try database.execute("""
                    CREATE TABLE scores (
                        chart_id INTEGER PRIMARY KEY, score INTEGER NOT NULL CHECK (score >= 0),
                        updated_at INTEGER NOT NULL, pure INTEGER, shiny_pure INTEGER,
                        far INTEGER, lost INTEGER, cleared INTEGER DEFAULT 1
                    )
                    """)
            } else {
                let required = currentVersion >= 3 ? expected : Array(expected.prefix(3))
                guard names.isSuperset(of: required),
                      columns.filter({ $0.primaryKey != 0 }).map({ $0.name }) == ["chart_id"],
                      columns.filter({ expected.contains($0.name) }).allSatisfy({ $0.type == "INTEGER" }) else {
                    throw ScoreStore.StoreError.incompatibleSchema
                }
                for name in expected.dropFirst(3) where !names.contains(name) {
                    if name == "cleared" {
                        try database.execute("ALTER TABLE scores ADD COLUMN cleared INTEGER DEFAULT 1")
                        try database.execute("UPDATE scores SET cleared = NULL")
                    } else {
                        try database.execute("ALTER TABLE scores ADD COLUMN \(name) INTEGER")
                    }
                }
            }
            if currentVersion < 4 {
                try database.execute("""
                    CREATE TABLE chart_plans (
                        chart_id INTEGER PRIMARY KEY, favorite INTEGER NOT NULL DEFAULT 0 CHECK (favorite IN (0, 1)),
                        target_score INTEGER, target_grade TEXT, target_rating REAL, updated_at INTEGER NOT NULL
                    )
                    """)
                try database.execute("""
                    CREATE TABLE score_history (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, created_at INTEGER NOT NULL, source TEXT NOT NULL,
                        added INTEGER NOT NULL, modified INTEGER NOT NULL, deleted INTEGER NOT NULL,
                        includes_plans INTEGER NOT NULL, snapshot TEXT NOT NULL
                    )
                    """)
                try database.execute("""
                    CREATE TABLE local_state (
                        id INTEGER PRIMARY KEY CHECK (id = 1), database_id TEXT NOT NULL,
                        score_revision INTEGER NOT NULL, state_revision INTEGER NOT NULL
                    )
                    """)
                try database.execute("""
                    INSERT INTO local_state (id, database_id, score_revision, state_revision) VALUES (1, ?, 0, 0)
                    """, bindings: [.text(UUID().uuidString)])
                try database.execute("PRAGMA user_version = 4")
            }
            if currentVersion < 5 {
                try database.execute("ALTER TABLE local_state ADD COLUMN practice_epoch INTEGER NOT NULL DEFAULT 0")
                try database.execute("""
                    CREATE TABLE practice_sync_baselines (
                        identity TEXT PRIMARY KEY, generation INTEGER NOT NULL, baseline TEXT NOT NULL
                    )
                    """)
                try database.execute("""
                    CREATE TABLE batch_score_receipts (
                        id TEXT PRIMARY KEY, content_fingerprint TEXT NOT NULL, receipt TEXT NOT NULL
                    )
                    """)
                try database.execute("PRAGMA user_version = 5")
            }
            if currentVersion < 6 {
                try database.execute("ALTER TABLE scores ADD COLUMN clear_type TEXT")
                try database.execute("ALTER TABLE scores ADD COLUMN alternate_clear TEXT")
                try database.execute("PRAGMA user_version = 6")
            }
            if currentVersion < 7 {
                try database.execute("CREATE TABLE historical_clears (chart_id INTEGER PRIMARY KEY, clear_type TEXT NOT NULL)")
                try database.execute("PRAGMA user_version = 7")
            }
            for (table, expectedColumns) in [
                ("historical_clears", ["chart_id", "clear_type"]),
                ("scores", ["clear_type", "alternate_clear"]),
                ("chart_plans", ["chart_id", "favorite", "target_score", "target_grade", "target_rating", "updated_at"]),
                ("score_history", ["id", "created_at", "source", "added", "modified", "deleted", "includes_plans", "snapshot"]),
                ("local_state", ["id", "database_id", "score_revision", "state_revision", "practice_epoch"]),
                ("practice_sync_baselines", ["identity", "generation", "baseline"]),
                ("batch_score_receipts", ["id", "content_fingerprint", "receipt"]),
            ] {
                let columns = try database.query("PRAGMA table_info(\(table))") { $0.string("name") ?? "" }
                guard Set(columns).isSuperset(of: expectedColumns) else { throw ScoreStore.StoreError.incompatibleSchema }
            }
            let revisions = try database.query("SELECT database_id, score_revision, state_revision FROM local_state WHERE id = 1") {
                $0.string("database_id") != nil && $0.int64("score_revision") != nil && $0.int64("state_revision") != nil
            }
            guard revisions == [true] else { throw ScoreStore.StoreError.incompatibleSchema }
        }
    }
}
