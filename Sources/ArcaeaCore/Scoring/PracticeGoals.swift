public enum PracticeGoalIssue: Equatable, Sendable {
    case missingChart
    case invalidConstant
    case invalidNotes
    case invalidTarget
    case exceedsTheoreticalMaximum
}

public enum PracticeTargetResolution: Equatable, Sendable {
    case noTarget
    case score(Int)
    case unreachable
    case invalid(PracticeGoalIssue)
}

public enum PracticeTargetStatus: Equatable, Sendable {
    case noTarget
    case pending
    case achieved
    case unavailable(PracticeGoalIssue)
}

public enum PracticeEntryThreshold: Equatable, Sendable {
    case score(Int)
    case unreachable
    case invalid(PracticeGoalIssue)
}

public struct PracticeB50Entry: Sendable {
    public let currentInB50: Bool
    public let threshold: PracticeEntryThreshold
}

public struct PracticeForecast: Sendable {
    public let targetStatus: PracticeTargetStatus
    public let resolution: PracticeTargetResolution
    public let entry: PracticeB50Entry
    public let futureCleared: Bool?
    public let candidate: LocalScore?
    public let usedExistingBest: Bool
    public let before: LocalBest
    public let after: LocalBest

    public var deltaB50: Double { after.b50 - before.b50 }
    public var deltaB10: Double { after.b10 - before.b10 }
    public var deltaEstimatedPtt: Double { after.estimatedPtt - before.estimatedPtt }
}

public enum PracticeGoals {
    public static func maximumScore(chart: Chart) -> Int? {
        guard chartIssue(chart) == nil else { return nil }
        return 10_000_000 + chart.notes
    }

    public static func validationIssue(plan: ChartPlan, chart: Chart?) -> PracticeGoalIssue? {
        guard plan.isValid else { return .invalidTarget }
        guard plan.hasTarget else { return nil }
        guard let chart else { return .missingChart }
        if let issue = chartIssue(chart) { return issue }
        let maximum = 10_000_000 + chart.notes
        if let score = plan.targetScore, score > maximum { return .exceedsTheoreticalMaximum }
        if let grade = plan.targetGrade, let score = ChartPlan.gradeThresholds[grade], score > maximum {
            return .exceedsTheoreticalMaximum
        }
        if let rating = plan.targetRating,
           !meetsRating(Potential.playRating(constant: chart.constant, score: Int64(maximum), cleared: true), target: rating) {
            return .exceedsTheoreticalMaximum
        }
        return nil
    }

    public static func resolveTarget(
        plan: ChartPlan, chart: Chart?, futureCleared: Bool?
    ) -> PracticeTargetResolution {
        if let issue = validationIssue(plan: plan, chart: chart) { return .invalid(issue) }
        guard plan.hasTarget, let chart else { return .noTarget }
        if let score = plan.targetScore { return .score(score) }
        if let grade = plan.targetGrade, let score = ChartPlan.gradeThresholds[grade] { return .score(score) }
        guard let target = plan.targetRating else { return .noTarget }
        let minimum = minimumScore(maximum: 10_000_000 + chart.notes) { score in
            meetsRating(Potential.playRating(constant: chart.constant, score: Int64(score), cleared: futureCleared),
                        target: target)
        }
        return minimum.map { .score($0) } ?? .unreachable
    }

    public static func status(plan: ChartPlan, chart: Chart?, record: LocalScore?) -> PracticeTargetStatus {
        if let issue = validationIssue(plan: plan, chart: chart) { return .unavailable(issue) }
        guard plan.hasTarget else { return .noTarget }
        guard let chart, let record else { return .pending }
        if let score = plan.targetScore { return record.value >= score ? .achieved : .pending }
        if let grade = plan.targetGrade, let score = ChartPlan.gradeThresholds[grade] {
            return record.value >= score ? .achieved : .pending
        }
        guard let target = plan.targetRating else { return .noTarget }
        let rating = Potential.playRating(constant: chart.constant, score: Int64(record.value), cleared: record.cleared)
        return meetsRating(rating, target: target) ? .achieved : .pending
    }

    public static func minimumB50Entry(
        chartID: Int, songs: [Song], scores: [Int: LocalScore], futureCleared: Bool?
    ) -> PracticeB50Entry {
        let before = LocalBest.from(songs: songs, scores: scores)
        return minimumB50Entry(chartID: chartID, songs: songs, scores: scores, futureCleared: futureCleared, before: before)
    }

    public static func forecast(
        chartID: Int, plan: ChartPlan, songs: [Song], scores: [Int: LocalScore], futureCleared: Bool?
    ) -> PracticeForecast {
        let chart = songs.lazy.flatMap(\.charts).first { $0.id == chartID }
        let before = LocalBest.from(songs: songs, scores: scores)
        let resolution = resolveTarget(plan: plan, chart: chart, futureCleared: futureCleared)
        let targetStatus = status(plan: plan, chart: chart, record: scores[chartID])
        let entry = minimumB50Entry(chartID: chartID, songs: songs, scores: scores, futureCleared: futureCleared, before: before)
        var candidate: LocalScore?
        var usedExistingBest = false
        var projectedScores = scores
        if case let .score(score) = resolution, let chart {
            let future = LocalScore(value: score, judgments: nil, cleared: futureCleared, updatedAt: 0)
            candidate = future
            let rating = Potential.playRating(constant: chart.constant, score: Int64(score), cleared: futureCleared)
            if let old = scores[chartID],
               Potential.playRating(constant: chart.constant, score: Int64(old.value), cleared: old.cleared) >= rating {
                usedExistingBest = true
            } else {
                projectedScores[chartID] = future
            }
        }
        return PracticeForecast(targetStatus: targetStatus, resolution: resolution, entry: entry,
                                futureCleared: futureCleared, candidate: candidate, usedExistingBest: usedExistingBest,
                                before: before, after: LocalBest.from(songs: songs, scores: projectedScores))
    }

    private static func minimumB50Entry(
        chartID: Int, songs: [Song], scores: [Int: LocalScore], futureCleared: Bool?, before: LocalBest
    ) -> PracticeB50Entry {
        let currentInB50 = before.entries.contains { $0.id == chartID }
        guard let chart = songs.lazy.flatMap(\.charts).first(where: { $0.id == chartID }) else {
            return PracticeB50Entry(currentInB50: currentInB50, threshold: .invalid(.missingChart))
        }
        if let issue = chartIssue(chart) {
            return PracticeB50Entry(currentInB50: currentInB50, threshold: .invalid(issue))
        }
        var competingScores = scores
        competingScores.removeValue(forKey: chartID)
        let minimum = minimumScore(maximum: 10_000_000 + chart.notes) { score in
            var candidateScores = competingScores
            candidateScores[chartID] = LocalScore(value: score, judgments: nil, cleared: futureCleared, updatedAt: 0)
            return LocalBest.from(songs: songs, scores: candidateScores).entries.contains { $0.id == chartID }
        }
        return PracticeB50Entry(currentInB50: currentInB50, threshold: minimum.map { .score($0) } ?? .unreachable)
    }

    private static func chartIssue(_ chart: Chart) -> PracticeGoalIssue? {
        guard chart.constant.isFinite, chart.constant >= 0 else { return .invalidConstant }
        let (maximum, overflow) = chart.notes.addingReportingOverflow(10_000_000)
        guard chart.notes > 0, !overflow else { return .invalidNotes }
        guard Potential.playRating(constant: chart.constant, score: Int64(maximum), cleared: true).isFinite else {
            return .invalidConstant
        }
        return nil
    }

    private static func meetsRating(_ rating: Double, target: Double) -> Bool {
        target - rating <= 1e-10
    }

    private static func minimumScore(maximum: Int, meets: (Int) -> Bool) -> Int? {
        guard meets(maximum) else { return nil }
        var lower = 0
        var upper = maximum
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if meets(middle) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return lower
    }
}
