import CryptoKit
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
        case stalePracticeContext
        case batchContentMismatch
        case invalidBatch
        case staleScorePlay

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
            case .stalePracticeContext:
                return "The practice confirmation is outdated. Fetch and review practice changes again."
            case .batchContentMismatch:
                return "This batch identifier or fingerprint refers to different confirmed results."
            case .invalidBatch:
                return "The batch contains invalid or too many confirmed results."
            case .staleScorePlay:
                return "这局成绩已更改，请重新打开谱面再校正。"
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
        try database.transaction { try currentSnapshot() }
    }

    public func readPracticeSyncState(identity: PracticeSyncIdentity) throws -> PracticeSyncRead {
        try database.transaction {
            let state = try practiceState(identity: identity)
            let plans = try allPlans()
            let context = PracticeSyncContext(identity: identity, databaseID: state.id, epoch: state.epoch,
                                              generation: state.generation, baselineRevision: state.baseline?.remote.revision,
                                              startingLocalPlans: plans)
            return PracticeSyncRead(context: context, baseline: state.baseline, localPlans: plans)
        }
    }

    public func acknowledgePracticeSync(
        context: PracticeSyncContext, plan: PracticeMergePlan, acceptedRevision: Int64,
        updatedAt: Int64 = ScoreStore.currentTimestamp()
    ) throws -> PracticeSyncAcknowledgment {
        guard plan.conflicts.isEmpty else { throw PracticeSyncError.unresolvedConflicts }
        guard plan.revision >= 0, plan.revision <= PracticeSnapshot.maximumRevision,
              context.baselineRevision.map({ plan.revision >= $0 }) ?? true,
              !plan.requiresUpload || plan.revision < PracticeSnapshot.maximumRevision,
              acceptedRevision == plan.revision + (plan.requiresUpload ? 1 : 0) else {
            throw PracticeSyncError.invalidRevision
        }
        guard plan.startingLocalPlans == context.startingLocalPlans,
              plan.mergedLocalPlans.values.allSatisfy(\.isValid) else { throw StoreError.stalePracticeContext }
        let remote = try PracticeSnapshot(revision: acceptedRevision, practice: plan.mergedPractice)
        return try database.transaction(immediate: true) {
            let state = try practiceState(identity: context.identity)
            guard state.id == context.databaseID, state.epoch == context.epoch,
                  state.generation == context.generation, state.generation < Int64.max,
                  state.baseline?.remote.revision == context.baselineRevision else {
                throw StoreError.stalePracticeContext
            }
            let current = try allPlans()
            var changed = false
            for chartID in plan.chartMapping.keys.sorted() {
                let start = context.startingLocalPlans[chartID] ?? ChartPlan()
                let merged = plan.mergedLocalPlans[chartID] ?? ChartPlan()
                let actual = current[chartID] ?? ChartPlan()
                let acceptTarget = Self.sameTarget(actual, start)
                let next = ChartPlan(favorite: actual.favorite == start.favorite ? merged.favorite : actual.favorite,
                    targetScore: acceptTarget ? merged.targetScore : actual.targetScore,
                    targetGrade: acceptTarget ? merged.targetGrade : actual.targetGrade,
                    targetRating: acceptTarget ? merged.targetRating : actual.targetRating, updatedAt: updatedAt)
                if actual.hasSameSettings(as: next) { continue }
                try database.execute("DELETE FROM chart_plans WHERE chart_id = ?", bindings: [.integer(Int64(chartID))])
                if !next.isEmpty { try insertPlan(ChartPlanRecord(chartID: chartID, plan: next)) }
                changed = true
            }
            if changed { try database.execute("UPDATE local_state SET state_revision = state_revision + 1 WHERE id = 1") }
            let confirmed = plan.mergedLocalPlans.filter { plan.chartMapping[$0.key] != nil }
            let baseline = PracticeSyncBaseline(remote: remote, localPlans: confirmed, chartMapping: plan.chartMapping)
            let text = String(decoding: try JSONEncoder().encode(baseline), as: UTF8.self)
            try database.execute("""
                INSERT INTO practice_sync_baselines (identity, generation, baseline) VALUES (?, ?, ?)
                ON CONFLICT(identity) DO UPDATE SET generation = excluded.generation, baseline = excluded.baseline
                """, bindings: [.text(try context.identity.storageKey), .integer(state.generation + 1), .text(text)])
            let actual = try allPlans()
            let pending = Set(actual.keys).union(confirmed.keys).filter {
                !(actual[$0] ?? ChartPlan()).hasSameSettings(as: confirmed[$0] ?? ChartPlan())
            }.count
            return PracticeSyncAcknowledgment(plans: actual, pendingLocalCount: pending, baseline: baseline)
        }
    }

    public static func batchFingerprint(records: [ScoreRecord]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return SHA256.hash(data: try encoder.encode(records)).map { String(format: "%02x", $0) }.joined()
    }

    public func batchReceipt(id: UUID) throws -> BatchScoreReceipt? {
        try database.query("SELECT content_fingerprint, receipt FROM batch_score_receipts WHERE id = ?",
                           bindings: [.text(id.uuidString)]) { row in
            guard let text = row.string("receipt"), let fingerprint = row.string("content_fingerprint") else {
                throw StoreError.invalidStoredScore
            }
            let receipt = try JSONDecoder().decode(BatchScoreReceipt.self, from: Data(text.utf8))
            guard receipt.id == id, receipt.contentFingerprint == fingerprint else { throw StoreError.invalidStoredScore }
            return receipt
        }.first
    }

    public func commitBatch(
        id: UUID, contentFingerprint: String, candidates: [BatchScoreCandidate],
        historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws -> BatchScoreCommit {
        let computed = try Self.batchFingerprint(records: candidates.map(\.record))
        guard computed == contentFingerprint else { throw StoreError.batchContentMismatch }
        return try database.transaction(immediate: true) {
            if let receipt = try batchReceipt(id: id) {
                guard receipt.contentFingerprint == computed else { throw StoreError.batchContentMismatch }
                return BatchScoreCommit(receipt: receipt, alreadyCommitted: true, snapshot: try currentSnapshot())
            }
            guard candidates.count <= 20 else { throw StoreError.invalidBatch }
            let before = try scoreRecords()
            var after = Dictionary(uniqueKeysWithValues: before.map { ($0.chartID, $0) })
            for candidate in candidates {
                let incoming = try Self.validatedPlay(candidate.record, chart: candidate.chart, retainingLegacyFailure: candidate.retainingLegacyFailure)
                let id = candidate.chart.id
                after[id] = after[id]?.adding(incoming) ?? ScoreRecord(chartID: id, highScore: incoming)
            }
            let records = after.values.sorted { $0.chartID < $1.chartID }
            let diff = try replaceScores(before: before, after: records, plans: nil, source: .batchOCR, timestamp: historyTimestamp)
            let historyID = diff.isEmpty ? nil : try history().first?.id
            let receipt = BatchScoreReceipt(id: id, contentFingerprint: computed, committedAt: historyTimestamp,
                                            historyID: historyID, summary: diff.summary)
            let text = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
            try database.execute("INSERT INTO batch_score_receipts (id, content_fingerprint, receipt) VALUES (?, ?, ?)",
                                 bindings: [.text(id.uuidString), .text(computed), .text(text)])
            return BatchScoreCommit(receipt: receipt, alreadyCommitted: false, snapshot: try currentSnapshot())
        }
    }

    public func previewSt3Import(_ report: St3Report) throws -> St3ImportPreview {
        try database.transaction {
            let state = try stateRevision()
            let before = try scoreRecords()
            let beforeClears = try historicalClears()
            var records = Dictionary(uniqueKeysWithValues: before.map { ($0.chartID, $0) })
            var clears = beforeClears
            var matched = Set<Int>()
            var rejected = 0
            var issues = report.issues
            for row in report.scores {
                let id = row.chart.id
                let candidate = ScoreRecord(chartID: id, play: row.play)
                do {
                    let play = try Self.validatedPlay(candidate, chart: row.chart,
                        retainingLegacyFailure: row.play.clearType == .trackLost && row.play.lost == 0)
                    matched.insert(id)
                    records[id] = records[id]?.adding(play) ?? ScoreRecord(chartID: id, highScore: play)
                } catch let error as StoreError {
                    rejected += 1
                    if issues.count < 50 { issues.append("谱面 #\(id) 的成绩已跳过。\(error.localizedDescription)") }
                }
            }
            for row in report.clears {
                let id = row.chart.id
                matched.insert(id)
                if row.clearType.priority > (clears[id]?.clearType.priority ?? ClearType.unknown.priority) {
                    clears[id] = HistoricalClear(clearType: row.clearType)
                }
            }
            let after = records.values.sorted { $0.chartID < $1.chartID }
            clears = HistoricalClear.preferred(clears, over: after)
            let summary = ScoreHistoryDiff(before: before, after: after, beforeClears: beforeClears, afterClears: clears).summary
            return St3ImportPreview(report: report, summary: summary,
                skippedChartCount: matched.count - summary.added - summary.modified, rejectedScoreCount: rejected,
                issues: issues, databaseID: state.id, revision: state.scores, records: after, historicalClears: clears)
        }
    }

    public func commitSt3Import(_ preview: St3ImportPreview, historyTimestamp: Int64 = ScoreStore.currentTimestamp()) throws {
        try database.transaction(immediate: true) {
            let state = try stateRevision()
            guard state.id == preview.databaseID, state.scores == preview.revision else { throw StoreError.stalePreview }
            try replaceScores(before: scoreRecords(), after: preview.records, plans: nil, source: .st3Import,
                              timestamp: historyTimestamp, historicalClears: preview.historicalClears)
        }
    }

    public func save(
        chart: Chart, score: Int, judgments: Judgments?, cleared: Bool?, updatedAt: Int64,
        clearType: ClearType? = nil,
        source: ScoreHistorySource = .manual, historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        let play = try Self.validatedPlay(ScoreRecord(
            chartID: chart.id, score: score, updatedAt: updatedAt, pure: judgments?.pure,
            shinyPure: judgments?.shinyPure, far: judgments?.far, lost: judgments?.lost, cleared: cleared,
            clearType: clearType
        ), chart: chart, inferFromEnteredJudgments: true)
        try addValidatedPlay(play, chartID: chart.id, source: source, historyTimestamp: historyTimestamp)
    }

    public func addPlay(chart: Chart, play: ScorePlay, source: ScoreHistorySource = .manual,
                        historyTimestamp: Int64 = ScoreStore.currentTimestamp()) throws {
        let validated = try Self.validatedPlay(ScoreRecord(chartID: chart.id, play: play), chart: chart)
        try addValidatedPlay(validated, chartID: chart.id, source: source, historyTimestamp: historyTimestamp)
    }

    private func addValidatedPlay(_ play: ScorePlay, chartID: Int, source: ScoreHistorySource, historyTimestamp: Int64) throws {
        try database.transaction(immediate: true) {
            let before = try scoreRecords()
            let record = before.first(where: { $0.chartID == chartID })?.adding(play) ?? ScoreRecord(chartID: chartID, highScore: play)
            let after = before.filter { $0.chartID != chartID } + [record]
            try replaceScores(before: before, after: after, plans: nil, source: source, timestamp: historyTimestamp)
        }
    }

    public func correct(chart: Chart, expected: ScorePlay, replacement: ScorePlay,
                        historyTimestamp: Int64 = ScoreStore.currentTimestamp()) throws {
        let candidate = ScoreRecord(chartID: chart.id, play: replacement)
        let play = try Self.validatedPlay(candidate, chart: chart)
        try database.transaction(immediate: true) {
            let before = try scoreRecords()
            guard let old = before.first(where: { $0.chartID == chart.id }),
                  old.highScore == expected || old.bestClear == expected else { throw StoreError.staleScorePlay }
            var record = ScoreRecord(chartID: chart.id, highScore: play)
            if old.highScore != expected { record = ScoreRecord(chartID: chart.id, highScore: old.highScore).adding(play) }
            if old.bestClear != expected { record = ScoreRecord(chartID: chart.id, highScore: old.bestClear).adding(play) }
            try replaceScores(before: before, after: before.filter { $0.chartID != chart.id } + [record],
                              plans: nil, source: .manual, timestamp: historyTimestamp)
        }
    }

    public func delete(
        chartId: Int, source: ScoreHistorySource = .delete,
        historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        try database.transaction(immediate: true) {
            let before = try scoreRecords()
            var clears = try historicalClears()
            clears.removeValue(forKey: chartId)
            try replaceScores(before: before, after: before.filter { $0.chartID != chartId },
                              plans: nil, source: source, timestamp: historyTimestamp, historicalClears: clears)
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
            return ScoreHistoryDetail(version: version, scores: snapshot.scores, historicalClears: snapshot.historicalClears ?? [:], plans: snapshot.plans)
        }
        guard let detail = rows.first else { throw StoreError.historyNotFound }
        return detail
    }

    public func previewRestore(historyID: Int64) throws -> ScoreRestorePreview {
        try database.transaction {
            let detail = try historyDetail(id: historyID)
            let state = try stateRevision()
            let records = try scoreRecords()
            let currentPlans = try allPlans()
            return ScoreRestorePreview(
                historyID: historyID, stateToken: detail.plans == nil ? state.scores : state.all,
                restoresPlans: detail.plans != nil,
                diff: ScoreHistoryDiff(before: records, after: detail.scores,
                                       beforeClears: try historicalClears(), afterClears: detail.historicalClears),
                currentScores: Dictionary(uniqueKeysWithValues: records.map { ($0.chartID, $0.localScore) }),
                changedPlanIDs: detail.plans.map { changedPlans(from: currentPlans, to: $0) } ?? [],
                currentPlans: currentPlans, databaseID: state.id
            )
        }
    }

    public func restore(
        _ preview: ScoreRestorePreview, selectedChartIDs: Set<Int>? = nil, restorePlans: Bool? = nil,
        historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        try database.transaction(immediate: true) {
            let state = try stateRevision()
            let token = preview.restoresPlans ? state.all : state.scores
            guard preview.stateToken == token, preview.databaseID == state.id else { throw StoreError.stalePreview }
            let detail = try historyDetail(id: preview.historyID)
            guard (detail.plans != nil) == preview.restoresPlans else { throw StoreError.stalePreview }
            let includePlans = restorePlans ?? (selectedChartIDs == nil)
            let plans = includePlans ? detail.plans : nil
            try replaceScores(before: scoreRecords(), after: detail.scores, plans: plans,
                              source: .historyRestore, timestamp: historyTimestamp, historicalClears: detail.historicalClears,
                              selectedChartIDs: selectedChartIDs)
            if plans != nil { try bumpPracticeEpoch() }
        }
    }

    public func encodeBackup() throws -> Data {
        try database.transaction {
            let backup = ScoreBackup(scores: try scoreRecords(), plans: try planRecords(), historicalClears: try historicalClears())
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
            let backup = try JSONDecoder().decode(ScoreBackupImport.self, from: data).backup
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
            let records = try scoreRecords()
            let currentPlans = try allPlans()
            return ScoreBackupRestorePreview(
                backup: backup, stateToken: state.all,
                diff: ScoreHistoryDiff(before: records, after: backup.scores,
                                       beforeClears: try historicalClears(), afterClears: backup.historicalClears),
                currentScores: Dictionary(uniqueKeysWithValues: records.map { ($0.chartID, $0.localScore) }),
                currentPlanCount: currentPlans.count, changedPlanIDs: changedPlans(from: currentPlans, to: backup.plans),
                currentPlans: currentPlans, databaseID: state.id
            )
        }
    }

    public func restoreBackup(
        _ preview: ScoreBackupRestorePreview, selectedChartIDs: Set<Int>? = nil, restorePlans: Bool? = nil,
        historyTimestamp: Int64 = ScoreStore.currentTimestamp()
    ) throws {
        try preview.backup.validate()
        try database.transaction(immediate: true) {
            let state = try stateRevision()
            guard state.all == preview.stateToken, state.id == preview.databaseID else { throw StoreError.stalePreview }
            let includePlans = restorePlans ?? (selectedChartIDs == nil)
            let plans: [ChartPlanRecord]? = includePlans ? preview.backup.plans : nil
            try replaceScores(before: scoreRecords(), after: preview.backup.scores, plans: plans,
                              source: .backupRestore, timestamp: historyTimestamp, historicalClears: preview.backup.historicalClears,
                              selectedChartIDs: selectedChartIDs)
            if plans != nil { try bumpPracticeEpoch() }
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

    private func currentSnapshot() throws -> ScoreStoreSnapshot {
        let records = Dictionary(uniqueKeysWithValues: try scoreRecords().map { ($0.chartID, $0) })
        return ScoreStoreSnapshot(records: records, historicalClears: try historicalClears(), scores: records.mapValues(\.localScore), plans: try allPlans(), history: try history())
    }

    private func historicalClears() throws -> [Int: HistoricalClear] {
        let entries = try database.query("SELECT chart_id, clear_type FROM historical_clears") { row -> (Int, HistoricalClear) in
            guard let id = row.int("chart_id"), let rawType = row.string("clear_type"),
                  let type = ClearType(rawValue: rawType), type != .unknown else { throw StoreError.invalidStoredScore }
            return (id, HistoricalClear(clearType: type))
        }
        return Dictionary(uniqueKeysWithValues: entries)
    }

    private func practiceState(identity: PracticeSyncIdentity) throws -> (id: String, epoch: Int64, generation: Int64, baseline: PracticeSyncBaseline?) {
        let states = try database.query("SELECT database_id, practice_epoch FROM local_state WHERE id = 1") { row in
            guard let id = row.string("database_id"), let epoch = row.int64("practice_epoch"), epoch >= 0 else {
                throw StoreError.incompatibleSchema
            }
            return (id, epoch)
        }
        guard let state = states.first else { throw StoreError.incompatibleSchema }
        let baselines = try database.query("SELECT generation, baseline FROM practice_sync_baselines WHERE identity = ?",
                                          bindings: [.text(try identity.storageKey)]) { row in
            guard let generation = row.int64("generation"), generation > 0, let text = row.string("baseline") else {
                throw StoreError.incompatibleSchema
            }
            let baseline = try JSONDecoder().decode(PracticeSyncBaseline.self, from: Data(text.utf8))
            guard baseline.localPlans.values.allSatisfy(\.isValid) else { throw StoreError.invalidPlan }
            return (generation, baseline)
        }
        return (state.0, state.1, baselines.first?.0 ?? 0, baselines.first?.1)
    }

    private func bumpPracticeEpoch() throws {
        try database.execute("UPDATE local_state SET practice_epoch = practice_epoch + 1 WHERE id = 1")
    }

    private static func sameTarget(_ left: ChartPlan, _ right: ChartPlan) -> Bool {
        left.targetScore == right.targetScore && left.targetGrade == right.targetGrade && left.targetRating == right.targetRating
    }

    private static func validatedPlay(_ record: ScoreRecord, chart: Chart, inferFromEnteredJudgments: Bool = false,
                                      retainingLegacyFailure: Bool = false) throws -> ScorePlay {
        guard record.chartID == chart.id, record.alternateClear == nil else { throw StoreError.invalidBatch }
        let maximum = try maximumScore(chart)
        guard (0...maximum).contains(record.score) else { throw StoreError.scoreOutOfRange(maximum: maximum) }
        guard record.isValid, retainingLegacyFailure || record.highScore.hasReachableClear,
              [record.pure, record.shinyPure, record.far, record.lost].allSatisfy({ ($0 ?? 0) <= chart.notes }) else {
            throw StoreError.inconsistentJudgments
        }
        let remaining = chart.notes - (record.far ?? 0) - (record.lost ?? 0)
        guard (record.pure ?? record.shinyPure ?? 0) <= remaining else { throw StoreError.inconsistentJudgments }
        if let pure = record.pure, record.far != nil, record.lost != nil, pure != remaining { throw StoreError.inconsistentJudgments }
        if let type = record.clearType, type == .pureMemory || type == .fullRecall,
           !canReachRecallScore(record, notes: chart.notes, type: type) {
            throw StoreError.inconsistentJudgments
        }
        guard let judgments = record.localScore.judgments else { return record.highScore }
        guard JudgmentRange.from(notes: chart.notes, far: judgments.far, lost: judgments.lost)?.fromScore(record.score) == judgments else {
            throw StoreError.inconsistentJudgments
        }
        guard inferFromEnteredJudgments, record.clearType == nil, record.cleared != false, judgments.lost == 0 else { return record.highScore }
        return ScorePlay(score: record.score, updatedAt: record.updatedAt, pure: judgments.pure, shinyPure: judgments.shinyPure,
                         far: judgments.far, lost: judgments.lost, clearType: judgments.far == 0 ? .pureMemory : .fullRecall)
    }

    private static func canReachRecallScore(_ record: ScoreRecord, notes: Int, type: ClearType) -> Bool {
        let fixedPure = type == .pureMemory ? notes : record.pure ?? record.far.map { notes - $0 }
        var leastPure = fixedPure ?? record.shinyPure ?? 0
        var mostPure = fixedPure ?? (notes - 1)
        guard leastPure <= mostPure else { return false }
        while leastPure < mostPure {
            let middle = leastPure + (mostPure - leastPure) / 2
            guard let range = JudgmentRange.from(notes: notes, far: notes - middle, lost: 0) else { return false }
            let maximum = range.scores.lowerBound + (record.shinyPure ?? middle)
            if maximum < record.score { leastPure = middle + 1 } else { mostPure = middle }
        }
        let far = notes - leastPure
        guard type != .fullRecall || far > 0,
              let judgments = JudgmentRange.from(notes: notes, far: far, lost: 0)?.fromScore(record.score) else { return false }
        return (record.pure ?? judgments.pure) == judgments.pure && (record.shinyPure ?? judgments.shinyPure) == judgments.shinyPure
            && (record.far ?? judgments.far) == judgments.far && (record.lost ?? judgments.lost) == judgments.lost
    }

    private func scoreRecords() throws -> [ScoreRecord] {
        try database.query("""
            SELECT chart_id, score, updated_at, pure, shiny_pure, far, lost, cleared, clear_type, alternate_clear FROM scores ORDER BY chart_id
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
            let clearType: ClearType
            if let text = row.string("clear_type") {
                guard let type = ClearType(rawValue: text), type.cleared == cleared else { throw StoreError.invalidStoredScore }
                clearType = type
            } else { clearType = ClearType(cleared: cleared) }
            let high = ScorePlay(score: score, updatedAt: updatedAt, pure: row.int("pure"), shinyPure: row.int("shiny_pure"),
                                 far: row.int("far"), lost: row.int("lost"), clearType: clearType)
            let best = try row.string("alternate_clear").map { try JSONDecoder().decode(ScorePlay.self, from: Data($0.utf8)) }
            let record = ScoreRecord(chartID: chartID, highScore: high, bestClear: best)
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

    @discardableResult private func replaceScores(
        before: [ScoreRecord], after targetScores: [ScoreRecord], plans: [ChartPlanRecord]?,
        source: ScoreHistorySource, timestamp: Int64, historicalClears requestedClears: [Int: HistoricalClear]? = nil,
        selectedChartIDs: Set<Int>? = nil
    ) throws -> ScoreHistoryDiff {
        let oldClears = try historicalClears()
        let targetClears = requestedClears ?? oldClears
        let after: [ScoreRecord]
        let newClears: [Int: HistoricalClear]
        if let selectedChartIDs {
            (after, newClears) = ScoreHistory.applySelectiveRestore(
                currentScores: before, targetScores: targetScores, currentClears: oldClears,
                targetClears: targetClears, selectedChartIDs: selectedChartIDs
            )
        } else {
            after = targetScores
            newClears = HistoricalClear.preferred(targetClears, over: after)
        }
        let diff = ScoreHistoryDiff(before: before, after: after, beforeClears: oldClears, afterClears: newClears)
        let planChanges = try plans.map { changedPlans(from: try allPlans(), to: $0) } ?? []
        guard !diff.isEmpty || !planChanges.isEmpty else { return diff }
        let snapshot = StoredScoreHistory(scores: before, plans: try plans.map { _ in try planRecords() }, historicalClears: oldClears.isEmpty ? nil : oldClears)
        let data = try JSONEncoder().encode(snapshot)
        guard let text = String(data: data, encoding: .utf8) else { throw StoreError.invalidStoredScore }
        try database.execute("""
            INSERT INTO score_history (created_at, source, added, modified, deleted, includes_plans, snapshot)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, bindings: [.integer(timestamp), .text(source.rawValue), .integer(Int64(diff.summary.added)),
                             .integer(Int64(diff.summary.modified)), .integer(Int64(diff.summary.deleted)),
                             .integer(plans == nil ? 0 : 1), .text(text)])
        for record in diff.deleted + diff.modified.map(\.before) {
            try database.execute("DELETE FROM scores WHERE chart_id = ?", bindings: [.integer(Int64(record.chartID))])
        }
        for record in diff.added + diff.modified.map(\.after) { try insertScore(record) }
        for change in diff.historicalChanges {
            let id = SQLiteValue.integer(Int64(change.chartID))
            if let clear = change.after {
                try database.execute("INSERT OR REPLACE INTO historical_clears (chart_id, clear_type) VALUES (?, ?)",
                                     bindings: [id, .text(clear.clearType.rawValue)])
            } else {
                try database.execute("DELETE FROM historical_clears WHERE chart_id = ?", bindings: [id])
            }
        }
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
        return diff
    }

    private func insertScore(_ record: ScoreRecord) throws {
        let alternate = try record.alternateClear.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try database.execute("""
            INSERT INTO scores (chart_id, score, updated_at, pure, shiny_pure, far, lost, cleared, clear_type, alternate_clear)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, bindings: [.integer(Int64(record.chartID)), .integer(Int64(record.score)), .integer(record.updatedAt),
                             Self.binding(record.pure), Self.binding(record.shinyPure), Self.binding(record.far),
                             Self.binding(record.lost), record.cleared.map { .integer($0 ? 1 : 0) } ?? .null,
                             record.clearType.map { .text($0.rawValue) } ?? .null, alternate.map { .text($0) } ?? .null])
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
