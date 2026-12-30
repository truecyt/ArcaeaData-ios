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
