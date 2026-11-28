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

    public init(
        chartID: Int, score: Int, updatedAt: Int64, pure: Int? = nil, shinyPure: Int? = nil,
        far: Int? = nil, lost: Int? = nil, cleared: Bool? = nil
    ) {
        self.chartID = chartID
        self.score = score
        self.updatedAt = updatedAt
        self.pure = pure
        self.shinyPure = shinyPure
        self.far = far
        self.lost = lost
        self.cleared = cleared
    }

    public var localScore: LocalScore {
        let judgments: Judgments?
        if let pure, let shinyPure, let far, let lost {
            judgments = Judgments(pure: pure, shinyPure: shinyPure, far: far, lost: lost)
        } else {
            judgments = nil
        }
        return LocalScore(value: score, judgments: judgments, cleared: cleared, updatedAt: updatedAt)
    }

    var isValid: Bool {
        guard score >= 0, [pure, shinyPure, far, lost].allSatisfy({ $0.map { $0 >= 0 } ?? true }) else {
            return false
        }
        if let pure, let shinyPure { return shinyPure <= pure }
        return true
    }

    func hasSameResult(as other: ScoreRecord) -> Bool {
        chartID == other.chartID && score == other.score && pure == other.pure && shinyPure == other.shinyPure
            && far == other.far && lost == other.lost && cleared == other.cleared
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

    public init(scores: [ScoreRecord], plans: [ChartPlanRecord]) {
        format = Self.formatIdentifier
        schemaVersion = 1
        self.scores = scores
        self.plans = plans
    }

    func validate() throws {
        guard format == Self.formatIdentifier, schemaVersion == 1,
              scores.count <= Self.maximumRecords, plans.count <= Self.maximumRecords,
              Set(scores.map(\.chartID)).count == scores.count,
              Set(plans.map(\.chartID)).count == plans.count,
              scores.allSatisfy(\.isValid), plans.allSatisfy({ $0.plan.isValid && !$0.plan.isEmpty }) else {
            throw ScoreStore.StoreError.invalidBackup
        }
    }
}

public struct ScoreBackupRestorePreview: Equatable, Sendable {
    public let backup: ScoreBackup
    public let stateToken: Int64
    public let diff: ScoreHistoryDiff
    public let currentPlanCount: Int
    public let changedPlanIDs: [Int]
    public let currentPlans: [Int: ChartPlan]
    let databaseID: String

    init(backup: ScoreBackup, stateToken: Int64, diff: ScoreHistoryDiff,
         currentPlanCount: Int, changedPlanIDs: [Int], currentPlans: [Int: ChartPlan], databaseID: String) {
        self.backup = backup
        self.stateToken = stateToken
        self.diff = diff
        self.currentPlanCount = currentPlanCount
        self.changedPlanIDs = changedPlanIDs
        self.currentPlans = currentPlans
        self.databaseID = databaseID
    }
}
