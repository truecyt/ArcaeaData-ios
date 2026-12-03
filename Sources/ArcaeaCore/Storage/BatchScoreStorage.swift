import Foundation

public struct BatchScoreCandidate: Equatable, Sendable {
    public let chart: Chart
    public let record: ScoreRecord
    let retainingLegacyFailure: Bool

    public init(chart: Chart, record: ScoreRecord, previouslyConfirmed: Bool = false) {
        self.chart = chart
        self.record = record
        retainingLegacyFailure = previouslyConfirmed && record.hasLegacyZeroLostFailure
    }
}

public struct BatchScoreReceipt: Codable, Equatable, Sendable {
    public let id: UUID
    public let contentFingerprint: String
    public let committedAt: Int64
    public let historyID: Int64?
    public let summary: ScoreChangeSummary
}

public struct BatchScoreCommit: Equatable, Sendable {
    public let receipt: BatchScoreReceipt
    public let alreadyCommitted: Bool
    public let snapshot: ScoreStoreSnapshot
}
