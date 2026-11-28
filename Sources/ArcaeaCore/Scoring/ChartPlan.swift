import Foundation

public struct ChartPlan: Codable, Equatable, Sendable {
    public let favorite: Bool
    public let targetScore: Int?
    public let targetGrade: String?
    public let targetRating: Double?
    public let updatedAt: Int64

    public init(
        favorite: Bool = false, targetScore: Int? = nil, targetGrade: String? = nil,
        targetRating: Double? = nil, updatedAt: Int64 = 0
    ) {
        self.favorite = favorite
        self.targetScore = targetScore
        self.targetGrade = targetGrade
        self.targetRating = targetRating
        self.updatedAt = updatedAt
    }

    public var hasTarget: Bool { targetScore != nil || targetGrade != nil || targetRating != nil }
    public var isEmpty: Bool { !favorite && !hasTarget }

    public static let gradeThresholds: [String: Int] = [
        "D": 0, "C": 8_600_000, "B": 8_900_000, "A": 9_200_000,
        "AA": 9_500_000, "EX": 9_800_000, "EX+": 9_900_000,
    ]

    var isValid: Bool {
        let count = [targetScore != nil, targetGrade != nil, targetRating != nil].filter { $0 }.count
        return count <= 1 && (targetScore.map { $0 >= 0 } ?? true)
            && (targetGrade.map { Self.gradeThresholds[$0] != nil } ?? true)
            && (targetRating.map { $0.isFinite && $0 >= 0 } ?? true)
    }

    func hasSameSettings(as other: ChartPlan) -> Bool {
        favorite == other.favorite && targetScore == other.targetScore && targetGrade == other.targetGrade
            && targetRating == other.targetRating
    }
}
