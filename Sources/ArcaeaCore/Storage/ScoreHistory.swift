import Foundation

public struct ScoreStoreSnapshot: Equatable, Sendable {
    public let records: [Int: ScoreRecord]
    public let historicalClears: [Int: HistoricalClear]
    public let scores: [Int: LocalScore]
    public let plans: [Int: ChartPlan]
    public let history: [ScoreHistoryVersion]
}

public enum ScoreHistorySource: String, Codable, Sendable {
    case manual
    case ocr
    case batchOCR
    case st3Import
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
    public let historicalChanges: [HistoricalClearChange]
    public let summary: ScoreChangeSummary

    public var isEmpty: Bool { added.isEmpty && modified.isEmpty && deleted.isEmpty && historicalChanges.isEmpty }

    init(before: [ScoreRecord], after: [ScoreRecord], beforeClears: [Int: HistoricalClear] = [:], afterClears: [Int: HistoricalClear] = [:]) {
        let previous = Dictionary(uniqueKeysWithValues: before.map { ($0.chartID, $0) })
        let next = Dictionary(uniqueKeysWithValues: after.map { ($0.chartID, $0) })
        added = after.filter { previous[$0.chartID] == nil }.sorted { $0.chartID < $1.chartID }
        deleted = before.filter { next[$0.chartID] == nil }.sorted { $0.chartID < $1.chartID }
        modified = after.compactMap { record in
            guard let old = previous[record.chartID], old.highScore != record.highScore || old.bestClear != record.bestClear else { return nil }
            return ScoreRecordChange(before: old, after: record)
        }.sorted { $0.chartID < $1.chartID }
        historicalChanges = Set(beforeClears.keys).union(afterClears.keys).sorted().compactMap { id in
            guard beforeClears[id] != afterClears[id] else { return nil }
            return HistoricalClearChange(chartID: id, before: beforeClears[id], after: afterClears[id])
        }
        let previousIDs = Set(previous.keys).union(beforeClears.keys)
        let nextIDs = Set(next.keys).union(afterClears.keys)
        let changedIDs = Set(modified.map(\.chartID)).union(historicalChanges.map(\.chartID))
            .union(added.map(\.chartID)).union(deleted.map(\.chartID))
        summary = ScoreChangeSummary(added: nextIDs.subtracting(previousIDs).count,
                                     modified: changedIDs.intersection(previousIDs).intersection(nextIDs).count,
                                     deleted: previousIDs.subtracting(nextIDs).count)
    }
}

public struct HistoricalClearChange: Equatable, Sendable {
    public let chartID: Int
    public let before: HistoricalClear?
    public let after: HistoricalClear?
}

public struct ScoreHistoryDetail: Equatable, Sendable {
    public let version: ScoreHistoryVersion
    public let scores: [ScoreRecord]
    public let historicalClears: [Int: HistoricalClear]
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
    let historicalClears: [Int: HistoricalClear]?

    var isValid: Bool {
        guard Set(scores.map(\.chartID)).count == scores.count, scores.allSatisfy(\.isValid) else { return false }
        if let historicalClears, HistoricalClear.preferred(historicalClears, over: scores) != historicalClears { return false }
        guard let plans else { return true }
        return Set(plans.map(\.chartID)).count == plans.count && plans.allSatisfy { $0.plan.isValid && !$0.plan.isEmpty }
    }
}
