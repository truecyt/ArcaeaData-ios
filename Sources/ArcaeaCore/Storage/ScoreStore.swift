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
        case invalidPlan
        case invalidBackup
        case backupTooLarge
        case historyNotFound
        case stalePreview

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
            case .invalidPlan:
                return "The practice target is invalid or exceeds the chart's theoretical maximum."
            case .invalidBackup:
                return "The local backup has an unsupported format or contains invalid records."
            case .backupTooLarge:
                return "The local backup exceeds the 8 MiB or 20,000-record limit."
            case .historyNotFound:
                return "This score version is no longer available."
            case .stalePreview:
                return "Local data changed after this preview. Review the changes again before restoring."
            }
        }
    }

    public static let historyLimit = 20
    private static let schemaVersion = ScoreStoreSchema.version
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
        try ScoreStoreSchema.migrate(database)
    }

    public func allScores() throws -> [Int: LocalScore] {
        Dictionary(uniqueKeysWithValues: try scoreRecords().map { ($0.chartID, $0.localScore) })
    }

    public func readState() throws -> ScoreStoreSnapshot {
        try database.transaction {
            ScoreStoreSnapshot(scores: try allScores(), plans: try allPlans(), history: try history())
        }
    }

    public func save(
        chart: Chart, score: Int, judgments: Judgments?, cleared: Bool?, updatedAt: Int64,
        source: ScoreHistorySource = .manual, historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        let maximum = try Self.maximumScore(chart)
        guard (0...maximum).contains(score) else { throw StoreError.scoreOutOfRange(maximum: maximum) }
        if let judgments,
           JudgmentRange.from(notes: chart.notes, far: judgments.far, lost: judgments.lost)?.fromScore(score) != judgments {
            throw StoreError.inconsistentJudgments
        }
        let record = ScoreRecord(
            chartID: chart.id, score: score, updatedAt: updatedAt, pure: judgments?.pure,
            shinyPure: judgments?.shinyPure, far: judgments?.far, lost: judgments?.lost, cleared: cleared
        )
        try database.transaction(immediate: true) {
            let before = try scoreRecords()
            if let old = before.first(where: { $0.chartID == chart.id }), old.hasSameResult(as: record) { return }
            let after = before.filter { $0.chartID != chart.id } + [record]
            try replaceScores(before: before, after: after, plans: nil, source: source, timestamp: historyTimestamp)
        }
    }

    public func delete(
        chartId: Int, source: ScoreHistorySource = .delete,
        historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        try database.transaction(immediate: true) {
            let before = try scoreRecords()
            try replaceScores(before: before, after: before.filter { $0.chartID != chartId },
                              plans: nil, source: source, timestamp: historyTimestamp)
        }
    }

    public func allPlans() throws -> [Int: ChartPlan] {
        Dictionary(uniqueKeysWithValues: try planRecords().map { ($0.chartID, $0.plan) })
    }

    public func setFavorite(chartID: Int, favorite: Bool, updatedAt: Int64) throws {
        try updatePlan(chartID: chartID) { current in
            ChartPlan(favorite: favorite, targetScore: current.targetScore, targetGrade: current.targetGrade,
                      targetRating: current.targetRating, updatedAt: updatedAt)
        }
    }

    public func setTarget(
        chart: Chart, score: Int? = nil, grade: String? = nil, rating: Double? = nil, updatedAt: Int64
    ) throws {
        let target = ChartPlan(targetScore: score, targetGrade: grade, targetRating: rating, updatedAt: updatedAt)
        guard target.isValid else { throw StoreError.invalidPlan }
        if target.hasTarget {
            let maximum = try Self.maximumScore(chart)
            guard (score ?? 0) <= maximum,
                  (grade.flatMap { ChartPlan.gradeThresholds[$0] } ?? 0) <= maximum,
                  (rating ?? 0) <= Potential.playRating(constant: chart.constant, score: Int64(maximum), cleared: true) + 1e-10
            else { throw StoreError.invalidPlan }
        }
        try updatePlan(chartID: chart.id) { current in
            ChartPlan(favorite: current.favorite, targetScore: score, targetGrade: grade,
                      targetRating: rating, updatedAt: updatedAt)
        }
    }

    public func clearTarget(chartID: Int, updatedAt: Int64) throws {
        try updatePlan(chartID: chartID) { current in
            ChartPlan(favorite: current.favorite, updatedAt: updatedAt)
        }
    }

    public func removePlan(chartID: Int) throws {
        try updatePlan(chartID: chartID) { _ in ChartPlan() }
    }

    public func history() throws -> [ScoreHistoryVersion] {
        try database.query("""
            SELECT id, created_at, source, added, modified, deleted, includes_plans
            FROM score_history ORDER BY id DESC
            """, map: Self.historyVersion)
    }

    public func historyDetail(id: Int64) throws -> ScoreHistoryDetail {
        let rows = try database.query("""
            SELECT id, created_at, source, added, modified, deleted, includes_plans, snapshot
            FROM score_history WHERE id = ?
            """, bindings: [.integer(id)]) { row -> ScoreHistoryDetail in
            guard let text = row.string("snapshot"), let data = text.data(using: .utf8) else {
                throw StoreError.invalidStoredScore
            }
            let snapshot = try JSONDecoder().decode(StoredScoreHistory.self, from: data)
            let version = try Self.historyVersion(row)
            guard snapshot.isValid, (snapshot.plans != nil) == version.includesPlans else {
                throw StoreError.invalidStoredScore
            }
            return ScoreHistoryDetail(version: version, scores: snapshot.scores, plans: snapshot.plans)
        }
        guard let detail = rows.first else { throw StoreError.historyNotFound }
        return detail
    }

    public func previewRestore(historyID: Int64) throws -> ScoreRestorePreview {
        try database.transaction {
            let detail = try historyDetail(id: historyID)
            let state = try stateRevision()
            let currentPlans = try allPlans()
            return ScoreRestorePreview(
                historyID: historyID, stateToken: detail.plans == nil ? state.scores : state.all,
                restoresPlans: detail.plans != nil,
                diff: ScoreHistoryDiff(before: try scoreRecords(), after: detail.scores),
                changedPlanIDs: detail.plans.map { changedPlans(from: currentPlans, to: $0) } ?? [],
                currentPlans: currentPlans, databaseID: state.id
            )
        }
    }

    public func restore(
        _ preview: ScoreRestorePreview, historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        try database.transaction(immediate: true) {
            let state = try stateRevision()
            let token = preview.restoresPlans ? state.all : state.scores
            guard preview.stateToken == token, preview.databaseID == state.id else { throw StoreError.stalePreview }
            let detail = try historyDetail(id: preview.historyID)
            guard (detail.plans != nil) == preview.restoresPlans else { throw StoreError.stalePreview }
            try replaceScores(before: scoreRecords(), after: detail.scores, plans: detail.plans,
                              source: .historyRestore, timestamp: historyTimestamp)
        }
    }

    public func encodeBackup() throws -> Data {
        try database.transaction {
            let backup = ScoreBackup(scores: try scoreRecords(), plans: try planRecords())
            try backup.validate()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(backup)
            guard data.count <= ScoreBackup.maximumBytes else { throw StoreError.backupTooLarge }
            return data
        }
    }

    public func decodeBackup(_ data: Data) throws -> ScoreBackup {
        guard data.count <= ScoreBackup.maximumBytes else { throw StoreError.backupTooLarge }
        do {
            let backup = try JSONDecoder().decode(ScoreBackup.self, from: data)
            try backup.validate()
            return backup
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.invalidBackup
        }
    }

    public func previewBackupRestore(data: Data) throws -> ScoreBackupRestorePreview {
        let backup = try decodeBackup(data)
        return try database.transaction {
            let state = try stateRevision()
            let currentPlans = try allPlans()
            return ScoreBackupRestorePreview(
                backup: backup, stateToken: state.all,
                diff: ScoreHistoryDiff(before: try scoreRecords(), after: backup.scores),
                currentPlanCount: currentPlans.count, changedPlanIDs: changedPlans(from: currentPlans, to: backup.plans),
                currentPlans: currentPlans, databaseID: state.id
            )
        }
    }

    public func restoreBackup(
        _ preview: ScoreBackupRestorePreview, historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        try preview.backup.validate()
        try database.transaction(immediate: true) {
            let state = try stateRevision()
            guard state.all == preview.stateToken, state.id == preview.databaseID else { throw StoreError.stalePreview }
            try replaceScores(before: scoreRecords(), after: preview.backup.scores, plans: preview.backup.plans,
                              source: .backupRestore, timestamp: historyTimestamp)
        }
    }

    public static func currentTimestamp() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000).rounded(.down))
    }

    private static func maximumScore(_ chart: Chart) throws -> Int {
        let (maximum, overflow) = 10_000_000.addingReportingOverflow(chart.notes)
        guard chart.notes > 0, !overflow else { throw StoreError.invalidChartNotes }
        return maximum
    }

    private func scoreRecords() throws -> [ScoreRecord] {
        try database.query("""
            SELECT chart_id, score, updated_at, pure, shiny_pure, far, lost, cleared FROM scores ORDER BY chart_id
            """) { row in
            guard let chartID = row.int("chart_id"), let score = row.int("score"),
                  let updatedAt = row.int64("updated_at") else { throw StoreError.invalidStoredScore }
            let cleared: Bool?
            switch row.int64("cleared") {
            case 0: cleared = false
            case 1: cleared = true
            case nil: cleared = nil
            default: throw StoreError.invalidStoredScore
            }
            let record = ScoreRecord(chartID: chartID, score: score, updatedAt: updatedAt,
                                     pure: row.int("pure"), shinyPure: row.int("shiny_pure"),
                                     far: row.int("far"), lost: row.int("lost"), cleared: cleared)
            guard record.isValid else { throw StoreError.invalidStoredScore }
            return record
        }
    }

    private func planRecords() throws -> [ChartPlanRecord] {
        try database.query("""
            SELECT chart_id, favorite, target_score, target_grade, target_rating, updated_at
            FROM chart_plans ORDER BY chart_id
            """) { row in
            guard let chartID = row.int("chart_id"), let updatedAt = row.int64("updated_at"),
                  let favorite = row.int("favorite"), favorite == 0 || favorite == 1 else { throw StoreError.invalidPlan }
            let plan = ChartPlan(favorite: favorite == 1, targetScore: row.int("target_score"),
                                 targetGrade: row.string("target_grade"), targetRating: row.double("target_rating"),
                                 updatedAt: updatedAt)
            guard plan.isValid, !plan.isEmpty else { throw StoreError.invalidPlan }
            return ChartPlanRecord(chartID: chartID, plan: plan)
        }
    }

    private func stateRevision() throws -> (id: String, scores: Int64, all: Int64) {
        let rows = try database.query("SELECT database_id, score_revision, state_revision FROM local_state WHERE id = 1") { row in
            guard let id = row.string("database_id"), let scores = row.int64("score_revision"),
                  let all = row.int64("state_revision") else { throw StoreError.incompatibleSchema }
            return (id: id, scores: scores, all: all)
        }
        guard let value = rows.first else { throw StoreError.incompatibleSchema }
        return value
    }

    private func changedPlans(from before: [Int: ChartPlan], to plans: [ChartPlanRecord]) -> [Int] {
        let after = Dictionary(uniqueKeysWithValues: plans.map { ($0.chartID, $0.plan) })
        return Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
    }

    private func updatePlan(chartID: Int, change: (ChartPlan) -> ChartPlan) throws {
        try database.transaction(immediate: true) {
            let old = try allPlans()[chartID]
            let next = change(old ?? ChartPlan())
            guard next.isValid else { throw StoreError.invalidPlan }
            if next.isEmpty, old == nil { return }
            if let old, old.hasSameSettings(as: next) { return }
            try database.execute("DELETE FROM chart_plans WHERE chart_id = ?", bindings: [.integer(Int64(chartID))])
            if !next.isEmpty { try insertPlan(ChartPlanRecord(chartID: chartID, plan: next)) }
            try database.execute("UPDATE local_state SET state_revision = state_revision + 1 WHERE id = 1")
        }
    }

    private func replaceScores(
        before: [ScoreRecord], after: [ScoreRecord], plans: [ChartPlanRecord]?,
        source: ScoreHistorySource, timestamp: Int64
    ) throws {
        let diff = ScoreHistoryDiff(before: before, after: after)
        let planChanges = try plans.map { changedPlans(from: try allPlans(), to: $0) } ?? []
        guard !diff.isEmpty || !planChanges.isEmpty else { return }
        let snapshot = StoredScoreHistory(scores: before, plans: try plans.map { _ in try planRecords() })
        let data = try JSONEncoder().encode(snapshot)
        guard let text = String(data: data, encoding: .utf8) else { throw StoreError.invalidStoredScore }
        try database.execute("""
            INSERT INTO score_history (created_at, source, added, modified, deleted, includes_plans, snapshot)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, bindings: [.integer(timestamp), .text(source.rawValue), .integer(Int64(diff.added.count)),
                             .integer(Int64(diff.modified.count)), .integer(Int64(diff.deleted.count)),
                             .integer(plans == nil ? 0 : 1), .text(text)])
        for record in diff.deleted + diff.modified.map(\.before) {
            try database.execute("DELETE FROM scores WHERE chart_id = ?", bindings: [.integer(Int64(record.chartID))])
        }
        for record in diff.added + diff.modified.map(\.after) { try insertScore(record) }
        if let plans {
            try database.execute("DELETE FROM chart_plans")
            for plan in plans { try insertPlan(plan) }
        }
        try database.execute("""
            UPDATE local_state SET score_revision = score_revision + ?, state_revision = state_revision + 1 WHERE id = 1
            """, bindings: [.integer(diff.isEmpty ? 0 : 1)])
        try database.execute("""
            DELETE FROM score_history WHERE id NOT IN (SELECT id FROM score_history ORDER BY id DESC LIMIT ?)
            """, bindings: [.integer(Int64(Self.historyLimit))])
    }

    private func insertScore(_ record: ScoreRecord) throws {
        try database.execute("""
            INSERT INTO scores (chart_id, score, updated_at, pure, shiny_pure, far, lost, cleared)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, bindings: [.integer(Int64(record.chartID)), .integer(Int64(record.score)), .integer(record.updatedAt),
                             Self.binding(record.pure), Self.binding(record.shinyPure), Self.binding(record.far),
                             Self.binding(record.lost), record.cleared.map { .integer($0 ? 1 : 0) } ?? .null])
    }

    private func insertPlan(_ record: ChartPlanRecord) throws {
        try database.execute("""
            INSERT INTO chart_plans (chart_id, favorite, target_score, target_grade, target_rating, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """, bindings: [.integer(Int64(record.chartID)), .integer(record.plan.favorite ? 1 : 0),
                             Self.binding(record.plan.targetScore), record.plan.targetGrade.map { .text($0) } ?? .null,
                             record.plan.targetRating.map { .real($0) } ?? .null, .integer(record.plan.updatedAt)])
    }

    private static func binding(_ value: Int?) -> SQLiteValue {
        value.map { .integer(Int64($0)) } ?? .null
    }

    private static func historyVersion(_ row: SQLiteRow) throws -> ScoreHistoryVersion {
        guard let id = row.int64("id"), let timestamp = row.int64("created_at"),
              let rawSource = row.string("source"), let source = ScoreHistorySource(rawValue: rawSource),
              let added = row.int("added"), let modified = row.int("modified"), let deleted = row.int("deleted"),
              added >= 0, modified >= 0, deleted >= 0,
              let includesPlans = row.int("includes_plans"), includesPlans == 0 || includesPlans == 1 else {
            throw StoreError.invalidStoredScore
        }
        return ScoreHistoryVersion(id: id, createdAt: timestamp, source: source,
                                   summary: ScoreChangeSummary(added: added, modified: modified, deleted: deleted),
                                   includesPlans: includesPlans == 1)
    }
}
