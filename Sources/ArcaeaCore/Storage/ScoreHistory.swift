import Foundation

public struct ScoreStoreSnapshot: Equatable, Sendable {
    public let records: [Int: ScoreRecord]
    public let scores: [Int: LocalScore]
    public let plans: [Int: ChartPlan]
    public let history: [ScoreHistoryVersion]
}

public enum ScoreHistorySource: String, Codable, Sendable {
    case manual
    case ocr
    case batchOCR
    case delete
    case historyRestore
    case backupRestore
}

public struct ScoreChangeSummary: Codable, Equatable, Sendable {
    public let added: Int
    public let modified: Int
    public let deleted: Int

    public init(added: Int, modified: Int, deleted: Int) {
        self.added = added
        self.modified = modified
        self.deleted = deleted
    }
}

public struct ScoreHistoryVersion: Equatable, Identifiable, Sendable {
    public let id: Int64
    public let createdAt: Int64
    public let source: ScoreHistorySource
    public let summary: ScoreChangeSummary
    public let includesPlans: Bool
}

public struct ScoreRecordChange: Equatable, Sendable {
    public let before: ScoreRecord
    public let after: ScoreRecord
    public var chartID: Int { before.chartID }
}

public struct ScoreHistoryDiff: Equatable, Sendable {
    public let added: [ScoreRecord]
    public let modified: [ScoreRecordChange]
    public let deleted: [ScoreRecord]

    public var summary: ScoreChangeSummary {
        ScoreChangeSummary(added: added.count, modified: modified.count, deleted: deleted.count)
    }

    public var isEmpty: Bool { added.isEmpty && modified.isEmpty && deleted.isEmpty }

    init(before: [ScoreRecord], after: [ScoreRecord]) {
        let previous = Dictionary(uniqueKeysWithValues: before.map { ($0.chartID, $0) })
        let next = Dictionary(uniqueKeysWithValues: after.map { ($0.chartID, $0) })
        added = after.filter { previous[$0.chartID] == nil }.sorted { $0.chartID < $1.chartID }
        deleted = before.filter { next[$0.chartID] == nil }.sorted { $0.chartID < $1.chartID }
        modified = after.compactMap { record in
            guard let old = previous[record.chartID], old.highScore != record.highScore || old.bestClear != record.bestClear else { return nil }
            return ScoreRecordChange(before: old, after: record)
        }.sorted { $0.chartID < $1.chartID }
    }
}

public struct ScoreHistoryDetail: Equatable, Sendable {
    public let version: ScoreHistoryVersion
    public let scores: [ScoreRecord]
    public let plans: [ChartPlanRecord]?
}

public struct ScoreRestorePreview: Equatable, Sendable {
    public let historyID: Int64
    public let stateToken: Int64
    public let restoresPlans: Bool
    public let diff: ScoreHistoryDiff
    public let changedPlanIDs: [Int]
    public let currentPlans: [Int: ChartPlan]
    let databaseID: String

    init(historyID: Int64, stateToken: Int64, restoresPlans: Bool,
         diff: ScoreHistoryDiff, changedPlanIDs: [Int], currentPlans: [Int: ChartPlan], databaseID: String) {
        self.historyID = historyID
        self.stateToken = stateToken
        self.restoresPlans = restoresPlans
        self.diff = diff
        self.changedPlanIDs = changedPlanIDs
        self.currentPlans = currentPlans
        self.databaseID = databaseID
    }
}

struct StoredScoreHistory: Codable {
    let scores: [ScoreRecord]
    let plans: [ChartPlanRecord]?

    var isValid: Bool {
        guard Set(scores.map(\.chartID)).count == scores.count, scores.allSatisfy(\.isValid) else { return false }
        guard let plans else { return true }
        return Set(plans.map(\.chartID)).count == plans.count && plans.allSatisfy { $0.plan.isValid && !$0.plan.isEmpty }
    }
}
