import Foundation

public struct ScoreRecord: Codable, Equatable, Sendable {
    public let chartID: Int
    public let score: Int
    public let updatedAt: Int64
    public let pure: Int?
    public let shinyPure: Int?
    public let far: Int?
    public let lost: Int?
    public let cleared: Bool?
    public let clearType: ClearType?
    private let storedAlternate: StoredAlternate?
    var alternateClear: ScorePlay? { storedAlternate?.play }

    private enum CodingKeys: String, CodingKey {
        case chartID, score, updatedAt, pure, shinyPure, far, lost, cleared, clearType
        case storedAlternate = "alternateClear"
    }

    private struct StoredAlternate: Codable, Equatable, Sendable {
        let score: Int
        let updatedAt: Int64
        let pure: Int?
        let shinyPure: Int?
        let far: Int?
        let lost: Int?
        let clearType: ClearType?
        let cleared: Bool?

        init(_ play: ScorePlay) {
            score = play.score
            updatedAt = play.updatedAt
            pure = play.pure
            shinyPure = play.shinyPure
            far = play.far
            lost = play.lost
            let legacyFailure = play.clearType == .trackLost && play.lost == 0
            clearType = legacyFailure ? nil : play.clearType
            cleared = legacyFailure ? false : nil
        }

        var play: ScorePlay {
            ScorePlay(score: score, updatedAt: updatedAt, pure: pure, shinyPure: shinyPure,
                      far: far, lost: lost, clearType: clearType ?? ClearType(cleared: cleared))
        }

        var hasValidLabel: Bool {
            if let clearType { return cleared == nil || clearType.cleared == cleared }
            return cleared == false && lost == 0
        }
    }

    public init(
        chartID: Int, score: Int, updatedAt: Int64, pure: Int? = nil, shinyPure: Int? = nil,
        far: Int? = nil, lost: Int? = nil, cleared: Bool? = nil, clearType: ClearType? = nil
    ) {
        self.chartID = chartID
        self.score = score
        self.updatedAt = updatedAt
        self.pure = pure
        self.shinyPure = shinyPure
        self.far = far
        self.lost = lost
        self.cleared = cleared ?? clearType?.cleared
        self.clearType = clearType
        storedAlternate = nil
    }

    public init(chartID: Int, play: ScorePlay) {
        self.init(chartID: chartID, score: play.score, updatedAt: play.updatedAt, pure: play.pure,
                  shinyPure: play.shinyPure, far: play.far, lost: play.lost, clearType: play.clearType)
    }

    public init(chartID: Int, highScore: ScorePlay, bestClear: ScorePlay? = nil) {
        self.chartID = chartID
        score = highScore.score
        updatedAt = highScore.updatedAt
        pure = highScore.pure
        shinyPure = highScore.shinyPure
        far = highScore.far
        lost = highScore.lost
        cleared = highScore.clearType.cleared
        clearType = highScore.clearType == ClearType(cleared: cleared) ? nil : highScore.clearType
        storedAlternate = bestClear == highScore ? nil : bestClear.map(StoredAlternate.init)
    }

    public var highScore: ScorePlay {
        ScorePlay(score: score, updatedAt: updatedAt, pure: pure, shinyPure: shinyPure,
                  far: far, lost: lost, clearType: clearType ?? ClearType(cleared: cleared))
    }

    public var bestClear: ScorePlay { alternateClear ?? highScore }
    public var localScore: LocalScore { highScore.localScore }
    public var hasLegacyZeroLostFailure: Bool { clearType == nil && cleared == false && lost == 0 }

    public func adding(_ play: ScorePlay) -> ScoreRecord {
        let high = play.beatsScore(of: highScore) ? play : highScore
        let best = play.beatsClear(of: bestClear) ? play : bestClear
        return ScoreRecord(chartID: chartID, highScore: high, bestClear: best)
    }

    var isValid: Bool {
        guard highScore.isValid, highScore.clearType.cleared == cleared else { return false }
        if let storedAlternate {
            let alternate = storedAlternate.play
            return storedAlternate.hasValidLabel && alternate.isValid && alternate.score <= score && !highScore.beatsClear(of: alternate)
        }
        return true
    }

    var hasValidExplicitPlays: Bool {
        guard isValid, clearType == nil || highScore.hasReachableClear else { return false }
        guard let storedAlternate, storedAlternate.clearType != nil else { return true }
        return storedAlternate.play.hasReachableClear
    }
}

public struct ChartPlanRecord: Codable, Equatable, Sendable {
    public let chartID: Int
    public let plan: ChartPlan

    public init(chartID: Int, plan: ChartPlan) {
        self.chartID = chartID
        self.plan = plan
    }
}

public struct ScoreBackup: Codable, Equatable, Sendable {
    public static let formatIdentifier = "dev.chartarchive.arcaea.local-backup"
    public static let maximumBytes = 8 * 1_024 * 1_024
    public static let maximumRecords = 20_000

    public let format: String
    public let schemaVersion: Int
    public let scores: [ScoreRecord]
    public let plans: [ChartPlanRecord]
    private let storedClears: [Int: HistoricalClear]?
    public var historicalClears: [Int: HistoricalClear] { storedClears ?? [:] }

    private enum CodingKeys: String, CodingKey {
        case format, schemaVersion, scores, plans
        case storedClears = "historicalClears"
    }

    public init(scores: [ScoreRecord], plans: [ChartPlanRecord], historicalClears: [Int: HistoricalClear] = [:]) {
        format = Self.formatIdentifier
        schemaVersion = historicalClears.isEmpty ? 2 : 3
        self.scores = scores
        self.plans = plans
        storedClears = historicalClears.isEmpty ? nil : historicalClears
    }

    func validate() throws {
        guard format == Self.formatIdentifier, (1...3).contains(schemaVersion),
              (schemaVersion == 3) == (storedClears != nil),
              scores.count <= Self.maximumRecords, plans.count <= Self.maximumRecords,
              historicalClears.count <= Self.maximumRecords,
              Set(scores.map(\.chartID)).union(historicalClears.keys).count <= Self.maximumRecords,
              HistoricalClear.preferred(historicalClears, over: scores) == historicalClears,
              Set(scores.map(\.chartID)).count == scores.count,
              Set(plans.map(\.chartID)).count == plans.count,
              scores.allSatisfy(\.hasValidExplicitPlays), plans.allSatisfy({ $0.plan.isValid && !$0.plan.isEmpty }) else {
            throw ScoreStore.StoreError.invalidBackup
        }
    }
}

/// Only the import path accepts untagged Android v1 files.
struct ScoreBackupImport: Decodable {
    let backup: ScoreBackup

    private enum Keys: CodingKey {
        case format, schemaVersion, exportedAt, scores, plans
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        if fields.contains(.format) {
            backup = try ScoreBackup(from: decoder)
            return
        }

        guard try fields.decode(Int.self, forKey: .schemaVersion) == 1 else {
            throw ScoreStore.StoreError.invalidBackup
        }
        _ = try fields.decode(Int64.self, forKey: .exportedAt)
        let scores = try fields.decode([AndroidScore].self, forKey: .scores)
        let plans = try fields.decode([AndroidPlan].self, forKey: .plans)
        // Check the original rows before splitting clears or dropping empty plans.
        guard scores.count <= ScoreBackup.maximumRecords, plans.count <= ScoreBackup.maximumRecords,
              Set(scores.map(\.chartId)).count == scores.count,
              Set(plans.map(\.chartId)).count == plans.count else {
            throw ScoreStore.StoreError.invalidBackup
        }

        var records: [ScoreRecord] = []
        var historical: [Int: HistoricalClear] = [:]
        for row in scores {
            let scoredBest = try row.bestClear?.scoredPlay(at: row.updatedAt)
            guard let high = try row.high?.scoredPlay(at: row.updatedAt) else {
                guard row.high == nil, let best = row.bestClear else { throw ScoreStore.StoreError.invalidBackup }
                historical[row.chartId] = HistoricalClear(clearType: best.clearType.value)
                continue
            }

            var alternate: ScorePlay?
            if let scoredBest {
                guard scoredBest.score <= high.score else { throw ScoreStore.StoreError.invalidBackup }
                if scoredBest.beatsClear(of: high) { alternate = scoredBest }
            } else if let type = row.bestClear?.clearType.value, type.priority > high.clearType.priority {
                historical[row.chartId] = HistoricalClear(clearType: type)
            }
            records.append(ScoreRecord(chartID: row.chartId, highScore: high, bestClear: alternate))
        }
        let planRecords = plans.filter { !$0.plan.isEmpty }.map { ChartPlanRecord(chartID: $0.chartId, plan: $0.plan) }
        backup = ScoreBackup(scores: records, plans: planRecords, historicalClears: historical)
    }

    private struct AndroidScore: Decodable {
        let chartId: Int
        let updatedAt: Int64
        let hiddenFromB50: Bool
        let high: AndroidPlay?
        let bestClear: AndroidPlay?
    }

    private struct AndroidPlay: Decodable {
        let score: Int?
        let clearType: ClearCode
        let pure: Int?
        let shinyPure: Int?
        let far: Int?
        let lost: Int?

        func scoredPlay(at updatedAt: Int64) throws -> ScorePlay? {
            guard let score else { return nil }
            let play = ScorePlay(score: score, updatedAt: updatedAt, pure: pure, shinyPure: shinyPure,
                                 far: far, lost: lost, clearType: clearType.value)
            // Validate explicit labels before ScoreRecord normalizes legacy clear flags.
            guard play.hasReachableClear else { throw ScoreStore.StoreError.invalidBackup }
            return play
        }
    }

    private struct ClearCode: Decodable {
        let value: ClearType

        init(from decoder: Decoder) throws {
            switch try decoder.singleValueContainer().decode(String.self) {
            case "P": value = .pureMemory
            case "F": value = .fullRecall
            case "C": value = .clear
            case "L": value = .trackLost
            case "U": value = .unknown
            default: throw ScoreStore.StoreError.invalidBackup
            }
        }
    }

    private struct AndroidPlan: Decodable {
        let chartId: Int
        let plan: ChartPlan

        private enum Keys: CodingKey { case chartId }

        init(from decoder: Decoder) throws {
            chartId = try decoder.container(keyedBy: Keys.self).decode(Int.self, forKey: .chartId)
            plan = try ChartPlan(from: decoder)
        }
    }
}

public struct ScoreBackupRestorePreview: Equatable, Sendable {
    public let backup: ScoreBackup
    public let stateToken: Int64
    public let diff: ScoreHistoryDiff
    public let currentScores: [Int: LocalScore]
    public let currentPlanCount: Int
    public let changedPlanIDs: [Int]
    public let currentPlans: [Int: ChartPlan]
    let databaseID: String

    init(backup: ScoreBackup, stateToken: Int64, diff: ScoreHistoryDiff, currentScores: [Int: LocalScore],
         currentPlanCount: Int, changedPlanIDs: [Int], currentPlans: [Int: ChartPlan], databaseID: String) {
        self.backup = backup
        self.stateToken = stateToken
        self.diff = diff
        self.currentScores = currentScores
        self.currentPlanCount = currentPlanCount
        self.changedPlanIDs = changedPlanIDs
        self.currentPlans = currentPlans
        self.databaseID = databaseID
    }
}
