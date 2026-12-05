import Foundation

public struct St3ImportPreview: Sendable {
    public let report: St3Report
    public let summary: ScoreChangeSummary
    public let skippedChartCount: Int
    public let rejectedScoreCount: Int
    public let issues: [String]
    let databaseID: String
    let revision: Int64
    let records: [ScoreRecord]
    let historicalClears: [Int: HistoricalClear]
}
