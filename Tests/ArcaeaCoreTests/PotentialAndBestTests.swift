import ArcaeaCore
import XCTest

final class PotentialAndBestTests: XCTestCase {
    func testPlayRatingSegmentsAndClearBonus() {
        XCTAssertEqual(Potential.playRating(constant: 10, score: 10_000_000, cleared: nil), 12)
        XCTAssertEqual(Potential.playRating(constant: 10, score: 9_900_000, cleared: false), 11.5)
        XCTAssertEqual(Potential.playRating(constant: 10, score: 9_800_000, cleared: false), 11)
        XCTAssertEqual(Potential.playRating(constant: 10, score: 9_500_000, cleared: false), 10)
        XCTAssertEqual(Potential.playRating(constant: 10, score: 9_500_000, cleared: true), 10.2)
        XCTAssertEqual(Potential.playRating(constant: 10, score: 9_350_000, cleared: false), 9.5)
        XCTAssertEqual(Potential.playRating(constant: 10, score: 0, cleared: nil), 0)
        XCTAssertEqual(Potential.playRating(constant: 10, score: 0, cleared: true), 0.2)
        XCTAssertEqual(Potential.playRating(constant: 10, score: .min, cleared: true), 0.2)
        XCTAssertEqual(Potential.playRating(constant: 10, score: .max, cleared: false), 12)
        XCTAssertEqual(Potential.playRating(constant: 1.00000000005, score: 9_500_000, cleared: nil), 1)
        XCTAssertEqual(Potential.playRating(constant: 1.00000000015, score: 9_500_000, cleared: nil), 1.0000000002)
    }

    func testGradeBoundaries() {
        let grades: [(Int, String)] = [
            (9_900_000, "EX+"), (9_899_999, "EX"), (9_800_000, "EX"),
            (9_799_999, "AA"), (9_500_000, "AA"), (9_499_999, "A"),
            (9_200_000, "A"), (9_199_999, "B"), (8_900_000, "B"),
            (8_899_999, "C"), (8_600_000, "C"), (8_599_999, "D"),
        ]
        for (score, grade) in grades {
            XCTAssertEqual(Potential.grade(score: score), grade, "score = \(score)")
        }
    }

    func testFormatEstimatedPttRoundingAndTruncation() {
        XCTAssertEqual(formatEstimatedPtt(12.34999999999), "12.350")
        XCTAssertEqual(formatEstimatedPtt(12.34999999995), "12.350")
        XCTAssertEqual(formatEstimatedPtt(12.3499), "12.349")
        XCTAssertEqual(formatEstimatedPtt(-12.3499), "-12.349")
        XCTAssertEqual(formatEstimatedPtt(-12.34999999995), "-12.350")
        XCTAssertEqual(formatEstimatedPtt(-0.0009), "0.000")
        XCTAssertEqual(formatEstimatedPtt(10.0), "10.000")
    }

    func testTiferet1417BidirectionalJudgments() throws {
        let allPure = try XCTUnwrap(JudgmentRange.from(notes: 1417, far: 0, lost: 0))
        XCTAssertEqual(allPure.pure, 1417)
        XCTAssertEqual(allPure.scores, 10_000_000...10_001_417)
        let judgments = try XCTUnwrap(allPure.fromScore(10_001_200))
        XCTAssertEqual(judgments, Judgments(pure: 1417, shinyPure: 1200, far: 0, lost: 0))
        XCTAssertEqual(judgments.smallPure, 217)
        XCTAssertEqual(allPure.fromShinyPure(1200), 10_001_200)
        XCTAssertEqual(judgmentLabels(judgments), ["P/1417(-217)", "F/0", "L/0"])

        let mixed = try XCTUnwrap(JudgmentRange.from(notes: 1417, far: 3, lost: 1))
        XCTAssertEqual(mixed.pure, 1413)
        XCTAssertEqual(mixed.scores, 9_982_357...9_983_770)
        XCTAssertEqual(mixed.fromScore(9_983_557), Judgments(pure: 1413, shinyPure: 1200, far: 3, lost: 1))
        XCTAssertEqual(mixed.fromShinyPure(1200), 9_983_557)
        XCTAssertEqual(mixed.fromShinyPure(1413), 9_983_770)
        XCTAssertNil(mixed.fromScore(9_982_356))
        XCTAssertNil(mixed.fromScore(9_983_771))
        XCTAssertNil(mixed.fromScore(.min))
        XCTAssertNil(mixed.fromShinyPure(-1))
        XCTAssertNil(mixed.fromShinyPure(.max))
    }

    func testJudgmentsInferBoundaryAt2237() {
        XCTAssertEqual(
            Judgments.infer(notes: 2236, score: 10_000_000),
            Judgments(pure: 2236, shinyPure: 0, far: 0, lost: 0)
        )
        XCTAssertNil(Judgments.infer(notes: 2237, score: 10_000_000))
        XCTAssertEqual(Judgments.infer(notes: 2237, score: 0), Judgments(pure: 0, shinyPure: 0, far: 0, lost: 2237))
        XCTAssertNil(Judgments.infer(notes: 0, score: 0))
        XCTAssertNil(Judgments.infer(notes: 1417, score: .max))
        XCTAssertEqual(judgmentLabels(nil), ["P/–", "F/–", "L/–"])
    }

    func testJudgmentRangeRejectsInvalidInputsWithoutOverflow() throws {
        XCTAssertNil(JudgmentRange.from(notes: 0, far: 0, lost: 0))
        XCTAssertNil(JudgmentRange.from(notes: 1417, far: -1, lost: 0))
        XCTAssertNil(JudgmentRange.from(notes: 1417, far: 1418, lost: 0))
        XCTAssertNil(JudgmentRange.from(notes: 1417, far: 1, lost: 1417))
        XCTAssertNil(JudgmentRange.from(notes: .max, far: .max, lost: 1))
        XCTAssertNil(JudgmentRange.from(notes: .max, far: 0, lost: 0))
        let large = try XCTUnwrap(JudgmentRange.from(notes: Int(Int32.max), far: 3, lost: 1))
        XCTAssertEqual(large.scores, 9_999_999...2_157_483_642)
    }

    func testLocalBestTieBreakAndEmptyState() {
        let song = makeSong(chartIDs: [2, 1])
        let score = LocalScore(value: 10_000_000, judgments: nil, cleared: nil, updatedAt: 1)
        let empty = LocalBest.from(songs: [song], scores: [100: score])
        XCTAssertEqual(empty.entries, [])
        XCTAssertEqual(empty.recordedCount, 0)
        XCTAssertEqual(empty.b50, 0)
        XCTAssertEqual(empty.b10, 0)
        XCTAssertEqual(empty.estimateText, "—")
        XCTAssertEqual(Potential.estimate(ratings: []), 0)

        let best = LocalBest.from(songs: [song], scores: [2: score, 1: score, 100: score])
        XCTAssertEqual(best.entries.map(\.chart.id), [1, 2])
        XCTAssertEqual(best.entries.map(\.record), [score, score])
        XCTAssertEqual(best.recordedCount, 2)
        XCTAssertEqual(best.b50, 24.0 / 50)
        XCTAssertEqual(best.b10, 24.0 / 10)
        XCTAssertEqual(Potential.estimate(ratings: [12, 12]), 48.0 / 60)
        XCTAssertEqual(best.estimateText, "0.800")
    }

    func testLocalBestCountsCatalogRecordsBeyondTop50() {
        let song = makeSong(chartIDs: Array((1...52).reversed()))
        let score = LocalScore(value: 10_000_000, judgments: nil, cleared: false, updatedAt: 1)
        let best = LocalBest.from(
            songs: [song],
            scores: Dictionary(uniqueKeysWithValues: (1...53).map { ($0, score) })
        )
        XCTAssertEqual(best.entries.map(\.chart.id), Array(1...50))
        XCTAssertEqual(best.recordedCount, 52)
        XCTAssertEqual(best.b50, 12)
        XCTAssertEqual(best.b10, 12)
        XCTAssertEqual(best.estimateText, "12.000")
        XCTAssertEqual(Potential.estimate(ratings: Array(1...52).map { Double($0) }), 1850.0 / 60)
    }

    private func makeSong(chartIDs: [Int]) -> Song {
        let charts = chartIDs.map {
            Chart(id: $0, songId: 1, difficulty: .ftr, level: "10", constant: 10, notes: 1417, version: "", variant: nil)
        }
        return Song(id: 1, title: "Tiferet", artist: "", pack: "", charts: charts)
    }
}
