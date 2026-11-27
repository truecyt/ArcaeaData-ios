extension Judgments {
    public static func infer(notes: Int, score: Int) -> Judgments? {
        guard notes > 0 else { return nil }
        if score == 0 {
            return Judgments(pure: 0, shinyPure: 0, far: 0, lost: notes)
        }
        // At this note count a Far can reach 10,000,000 with enough shiny Pures.
        guard notes < 2237 else { return nil }
        return JudgmentRange.from(notes: notes, far: 0, lost: 0)?.fromScore(score)
    }
}

public struct JudgmentRange: Sendable {
    public let pure: Int
    public let scores: ClosedRange<Int>
    private let far: Int
    private let lost: Int

    private init(pure: Int, far: Int, lost: Int, scores: ClosedRange<Int>) {
        self.pure = pure
        self.far = far
        self.lost = lost
        self.scores = scores
    }

    public static func from(notes: Int, far: Int, lost: Int) -> JudgmentRange? {
        guard notes > 0, (0...notes).contains(far), (0...(notes - far)).contains(lost) else {
            return nil
        }
        // The numerator is at most 20,000,000 times the note count.
        guard let noteCount = Int64(exactly: notes), noteCount <= Int64.max / 20_000_000 else {
            return nil
        }

        let pure = notes - far - lost
        let base = Int(10_000_000 * (2 * Int64(pure) + Int64(far)) / (2 * noteCount))
        let (maximum, overflow) = base.addingReportingOverflow(pure)
        guard !overflow else { return nil }
        return JudgmentRange(pure: pure, far: far, lost: lost, scores: base...maximum)
    }

    public func fromScore(_ score: Int) -> Judgments? {
        guard scores.contains(score) else { return nil }
        return Judgments(pure: pure, shinyPure: score - scores.lowerBound, far: far, lost: lost)
    }

    public func fromShinyPure(_ shiny: Int) -> Int? {
        guard (0...pure).contains(shiny) else { return nil }
        return scores.lowerBound + shiny
    }
}

public func judgmentLabels(_ judgments: Judgments?) -> [String] {
    guard let judgments else { return ["P/–", "F/–", "L/–"] }
    return ["P/\(judgments.pure)(-\(judgments.smallPure))", "F/\(judgments.far)", "L/\(judgments.lost)"]
}
