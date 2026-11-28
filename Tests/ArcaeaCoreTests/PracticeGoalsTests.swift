import ArcaeaCore
import XCTest

final class PracticeGoalsTests: XCTestCase {
    func testScoreAndGradeTargetsRequireAnActualRecordIncludingD() {
        let chart = makeChart()
        for (grade, score) in ["D": 0, "C": 8_600_000, "B": 8_900_000, "A": 9_200_000,
                               "AA": 9_500_000, "EX": 9_800_000, "EX+": 9_900_000] {
            let plan = ChartPlan(targetGrade: grade)
            XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: chart, futureCleared: nil), .score(score))
            XCTAssertEqual(PracticeGoals.status(plan: plan, chart: chart, record: nil), .pending)
            XCTAssertEqual(PracticeGoals.status(plan: plan, chart: chart, record: record(score)), .achieved)
            if score > 0 {
                XCTAssertEqual(PracticeGoals.status(plan: plan, chart: chart, record: record(score - 1)), .pending)
            }
        }
        let plan = ChartPlan(targetScore: 9_700_000)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: chart, record: record(9_699_999)), .pending)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: chart, record: record(9_700_000)), .achieved)
    }

    func testRatingCompletionUsesActualThreeStateClearAndTolerance() {
        let plan = ChartPlan(targetRating: 10.2)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: makeChart(), record: nil), .pending)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: makeChart(), record: record(9_500_000)), .pending)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: makeChart(), record: record(9_500_000, cleared: false)), .pending)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: makeChart(), record: record(9_500_000, cleared: true)), .achieved)
        XCTAssertEqual(PracticeGoals.status(plan: ChartPlan(targetRating: 10.20000000005), chart: makeChart(),
                                           record: record(9_500_000, cleared: true)), .achieved)
        XCTAssertEqual(PracticeGoals.status(plan: ChartPlan(targetRating: 10.2000000002), chart: makeChart(),
                                           record: record(9_500_000, cleared: true)), .pending)
    }

    func testRatingResolutionFindsFirstIntegerWithSelectedClear() {
        let plan = ChartPlan(targetRating: 10.2)
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: makeChart(), futureCleared: true), .score(9_500_000))
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: makeChart(), futureCleared: false), .score(9_560_000))
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: makeChart(), futureCleared: nil), .score(9_560_000))
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: ChartPlan(targetRating: 0), chart: makeChart(), futureCleared: nil), .score(0))
        XCTAssertEqual(PracticeGoals.status(plan: ChartPlan(targetRating: 0), chart: makeChart(), record: nil), .pending)
    }

    func testSelectedClearUnreachableIsDistinctFromPermanentInvalidTarget() {
        let plan = ChartPlan(targetRating: 12.1)
        XCTAssertNil(PracticeGoals.validationIssue(plan: plan, chart: makeChart()))
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: makeChart(), futureCleared: true), .score(9_980_000))
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: makeChart(), futureCleared: false), .unreachable)
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: makeChart(), futureCleared: nil), .unreachable)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: makeChart(), record: record(10_000_000, cleared: true)), .achieved)
        XCTAssertEqual(PracticeGoals.validationIssue(plan: ChartPlan(targetRating: 12.200001), chart: makeChart()), .exceedsTheoreticalMaximum)
    }

    func testInvalidTargetsAreExplicitAndNeverAchieved() {
        let invalid = [ChartPlan(targetScore: -1), ChartPlan(targetGrade: "PM"), ChartPlan(targetGrade: "FR"),
                       ChartPlan(targetRating: .nan), ChartPlan(targetRating: .infinity), ChartPlan(targetRating: -1),
                       ChartPlan(targetScore: 1, targetGrade: "D")]
        for plan in invalid {
            XCTAssertEqual(PracticeGoals.validationIssue(plan: plan, chart: makeChart()), .invalidTarget)
            XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: makeChart(), futureCleared: true), .invalid(.invalidTarget))
            XCTAssertEqual(PracticeGoals.status(plan: plan, chart: makeChart(), record: record(10_001_000)), .unavailable(.invalidTarget))
        }
        XCTAssertEqual(PracticeGoals.validationIssue(plan: ChartPlan(targetScore: 10_001_418), chart: makeChart()), .exceedsTheoreticalMaximum)
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: ChartPlan(targetScore: 10_001_417), chart: makeChart(), futureCleared: nil), .score(10_001_417))
    }

    func testMissingChartAndInvalidCatalogValuesAreExplicit() {
        let plan = ChartPlan(targetGrade: "EX")
        XCTAssertEqual(PracticeGoals.validationIssue(plan: plan, chart: nil), .missingChart)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: nil, record: record(10_000_000)), .unavailable(.missingChart))
        for constant in [Double.nan, .infinity, -.infinity, -.leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            XCTAssertEqual(PracticeGoals.validationIssue(plan: plan, chart: makeChart(constant: constant)), .invalidConstant)
        }
        for notes in [0, -1, Int.max, Int.max - 9_999_999] {
            XCTAssertEqual(PracticeGoals.validationIssue(plan: plan, chart: makeChart(notes: notes)), .invalidNotes)
        }
        XCTAssertEqual(PracticeGoals.maximumScore(chart: makeChart(notes: Int(Int32.max))), 2_157_483_647)
    }

    func testFavoriteWithoutGoalHasNoTargetStatusOrCandidate() {
        let forecast = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(favorite: true), songs: [makeSong(ids: [1])],
                                             scores: [:], futureCleared: nil)
        XCTAssertEqual(forecast.targetStatus, .noTarget)
        XCTAssertEqual(forecast.resolution, .noTarget)
        XCTAssertNil(forecast.candidate)
        XCTAssertEqual(forecast.deltaEstimatedPtt, 0)
    }

    func testAbsoluteEntryThresholdExcludesOwnOldRecordAndUsesIDTies() {
        let songs = [makeSong(ids: Array(1...52))]
        let scores = Dictionary(uniqueKeysWithValues: (1...52).map { ($0, record(9_800_000, cleared: false)) })
        let highID = PracticeGoals.minimumB50Entry(chartID: 52, songs: songs, scores: scores, futureCleared: false)
        XCTAssertFalse(highID.currentInB50)
        XCTAssertEqual(highID.threshold, .score(9_800_001))
        let lowID = PracticeGoals.minimumB50Entry(chartID: 1, songs: songs, scores: scores, futureCleared: false)
        XCTAssertTrue(lowID.currentInB50)
        XCTAssertEqual(lowID.threshold, .score(9_800_000))
        var withOldHigh = scores
        withOldHigh[52] = record(10_000_000, cleared: true)
        let replaced = PracticeGoals.minimumB50Entry(chartID: 52, songs: songs, scores: withOldHigh, futureCleared: false)
        XCTAssertTrue(replaced.currentInB50)
        XCTAssertEqual(replaced.threshold, .score(9_800_001))
        let zeroSongs = [makeSong(ids: Array(0...51))]
        XCTAssertEqual(PracticeGoals.minimumB50Entry(chartID: 0, songs: zeroSongs, scores: scores,
                                                    futureCleared: false).threshold, .score(9_800_000))
    }

    func testEntryThresholdAndPreviousIntegerAgainstCompleteReranking() {
        let songs = [makeSong(ids: Array(0...52))]
        let scores = Dictionary(uniqueKeysWithValues: (1...52).map { ($0, record(9_800_000, cleared: false)) })
        for (chartID, minimum) in [(0, 9_800_000), (52, 9_800_001)] {
            let result = PracticeGoals.minimumB50Entry(chartID: chartID, songs: songs, scores: scores, futureCleared: false)
            XCTAssertEqual(result.threshold, .score(minimum))
            var atMinimum = scores
            atMinimum[chartID] = record(minimum, cleared: false)
            XCTAssertTrue(LocalBest.from(songs: songs, scores: atMinimum).entries.contains { $0.id == chartID })
            atMinimum[chartID] = record(minimum - 1, cleared: false)
            XCTAssertFalse(LocalBest.from(songs: songs, scores: atMinimum).entries.contains { $0.id == chartID })
        }
    }

    func testEntryThresholdUsesSelectedClearWithoutChangingCurrentMembership() {
        let songs = [makeSong(ids: Array(1...52))]
        let scores = Dictionary(uniqueKeysWithValues: (1...52).map { ($0, record(9_800_000, cleared: false)) })
        let clear = PracticeGoals.minimumB50Entry(chartID: 52, songs: songs, scores: scores, futureCleared: true)
        XCTAssertEqual(clear.threshold, .score(9_740_001))
        XCTAssertFalse(clear.currentInB50)
        XCTAssertEqual(PracticeGoals.minimumB50Entry(chartID: 52, songs: songs, scores: scores,
                                                    futureCleared: nil).threshold, .score(9_800_001))
    }

    func testFullSetProjectionMovesExcludedRecordIntoTopTenWithDoubleWeight() throws {
        let songs = [makeSong(ids: Array(1...52))]
        let scores = Dictionary(uniqueKeysWithValues: (1...52).map { ($0, record(9_800_000, cleared: false)) })
        let forecast = PracticeGoals.forecast(chartID: 52, plan: ChartPlan(targetScore: 9_900_000), songs: songs,
                                             scores: scores, futureCleared: false)
        XCTAssertEqual(forecast.before.b50, 11)
        XCTAssertEqual(forecast.before.b10, 11)
        XCTAssertEqual(forecast.before.estimatedPtt, 11)
        XCTAssertEqual(forecast.after.b50, 550.5 / 50, accuracy: 1e-12)
        XCTAssertEqual(forecast.after.b10, 110.5 / 10, accuracy: 1e-12)
        XCTAssertEqual(forecast.after.estimatedPtt, 661.0 / 60, accuracy: 1e-12)
        XCTAssertEqual(forecast.deltaB50, 0.01, accuracy: 1e-12)
        XCTAssertEqual(forecast.deltaB10, 0.05, accuracy: 1e-12)
        XCTAssertEqual(forecast.deltaEstimatedPtt, 1.0 / 60, accuracy: 1e-12)
        XCTAssertEqual(forecast.after.entries.first?.id, 52)
        XCTAssertEqual(forecast.after.entries.last?.id, 49)
        XCTAssertEqual(forecast.after.recordedCount, 52)
        XCTAssertEqual(forecast.targetStatus, .pending)
        XCTAssertEqual(forecast.resolution, .score(9_900_000))
        XCTAssertEqual(forecast.candidate?.cleared, false)
        XCTAssertNil(forecast.candidate?.judgments)
        XCTAssertFalse(forecast.usedExistingBest)
    }

    func testEmptyBaselineUsesFixedZeroFilledDenominatorsAndNoInventedJudgments() throws {
        for (clear, rating) in [(nil as Bool?, 10.0), (false, 10.0), (true, 10.2)] {
            let forecast = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(targetScore: 9_500_000),
                                                 songs: [makeSong(ids: [1])], scores: [:], futureCleared: clear)
            XCTAssertEqual(forecast.before.estimatedPtt, 0)
            XCTAssertEqual(forecast.after.b50, rating / 50, accuracy: 1e-12)
            XCTAssertEqual(forecast.after.b10, rating / 10, accuracy: 1e-12)
            XCTAssertEqual(forecast.after.estimatedPtt, rating * 2 / 60, accuracy: 1e-12)
            XCTAssertEqual(forecast.futureCleared, clear)
            XCTAssertNil(try XCTUnwrap(forecast.candidate).judgments)
            XCTAssertEqual(forecast.entry.threshold, .score(0))
        }
        let perfect = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(targetScore: 10_001_417),
                                             songs: [makeSong(ids: [1])], scores: [:], futureCleared: nil)
        XCTAssertNil(try XCTUnwrap(perfect.candidate).judgments)
    }

    func testLowerTargetRetainsOldHigherRatingWithItsActualClearAndJudgments() throws {
        let judgments = Judgments(pure: 1417, shinyPure: 1417, far: 0, lost: 0)
        let old = LocalScore(value: 10_001_417, judgments: judgments, cleared: true, updatedAt: 500)
        let forecast = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(targetScore: 9_500_000),
                                             songs: [makeSong(ids: [1])], scores: [1: old], futureCleared: false)
        XCTAssertTrue(forecast.usedExistingBest)
        XCTAssertEqual(forecast.after.entries.first?.record, old)
        XCTAssertEqual(forecast.candidate?.value, 9_500_000)
        XCTAssertEqual(forecast.deltaEstimatedPtt, 0)
        XCTAssertEqual(forecast.deltaB50, 0)
        XCTAssertEqual(forecast.deltaB10, 0)
        XCTAssertEqual(forecast.targetStatus, .achieved)
    }

    func testLowerScoreWithHigherClearRatingCanImproveForecast() {
        let forecast = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(targetScore: 9_500_000),
                                             songs: [makeSong(ids: [1])], scores: [1: record(9_530_000, cleared: false)],
                                             futureCleared: true)
        XCTAssertFalse(forecast.usedExistingBest)
        XCTAssertEqual(forecast.after.entries.first?.rating, 10.2)
        XCTAssertEqual(forecast.deltaEstimatedPtt, 0.2 / 60, accuracy: 1e-12)
    }

    func testEqualRatingRetainsExistingRecordWithoutMarkingHigherScoreGoalAchieved() {
        let old = record(9_500_000, cleared: true)
        let forecast = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(targetScore: 9_560_000),
                                             songs: [makeSong(ids: [1])], scores: [1: old], futureCleared: nil)
        XCTAssertEqual(forecast.targetStatus, .pending)
        XCTAssertEqual(forecast.candidate?.value, 9_560_000)
        XCTAssertTrue(forecast.usedExistingBest)
        XCTAssertEqual(forecast.after.entries.first?.record, old)
        XCTAssertEqual(forecast.deltaEstimatedPtt, 0)
    }

    func testMaximumCannotEnterAgainstFiftyBetterRatings() {
        let competitors = makeSong(ids: Array(1...50), constant: 11)
        let target = makeSong(ids: [51])
        let scores = Dictionary(uniqueKeysWithValues: (1...50).map { ($0, record(10_000_000, cleared: true)) })
        let entry = PracticeGoals.minimumB50Entry(chartID: 51, songs: [competitors, target], scores: scores, futureCleared: true)
        XCTAssertEqual(entry.threshold, .unreachable)
        XCTAssertFalse(entry.currentInB50)
        XCTAssertEqual(PracticeGoals.minimumB50Entry(chartID: 999, songs: [competitors], scores: scores,
                                                    futureCleared: nil).threshold, .invalid(.missingChart))
    }

    func testTieAtTheoreticalRatingCapCanBeUnreachableByChartID() {
        let songs = [makeSong(ids: Array(0...51))]
        let scores = Dictionary(uniqueKeysWithValues: (1...51).map { ($0, record(10_000_000, cleared: false)) })
        XCTAssertEqual(PracticeGoals.minimumB50Entry(chartID: 51, songs: songs, scores: scores,
                                                    futureCleared: false).threshold, .unreachable)
        XCTAssertEqual(PracticeGoals.minimumB50Entry(chartID: 0, songs: songs, scores: scores,
                                                    futureCleared: false).threshold, .score(10_000_000))
    }

    func testMissingCatalogRecordsRemainOutsideRankingAndInvalidValuesDoNotPoisonForecast() {
        let songs = [makeSong(ids: [1]), makeSong(ids: [2], constant: .nan), makeSong(ids: [3], constant: .infinity),
                     makeSong(ids: [4], constant: .greatestFiniteMagnitude)]
        let scores = [1: record(9_500_000), 2: record(10_000_000), 3: record(10_000_000),
                      4: record(10_000_000), 999: record(10_000_000)]
        let forecast = PracticeGoals.forecast(chartID: 999, plan: ChartPlan(targetScore: 9_800_000),
                                             songs: songs, scores: scores, futureCleared: nil)
        XCTAssertEqual(forecast.resolution, .invalid(.missingChart))
        XCTAssertEqual(forecast.targetStatus, .unavailable(.missingChart))
        XCTAssertEqual(forecast.before.recordedCount, 1)
        XCTAssertEqual(forecast.before.estimatedPtt, 20.0 / 60, accuracy: 1e-12)
        XCTAssertEqual(forecast.after.estimatedPtt, forecast.before.estimatedPtt)
        XCTAssertNil(forecast.candidate)
    }

    func testInvalidChartForecastLeavesBaselineAndReturnsEntryReason() {
        let invalidChart = makeChart(notes: .max)
        let song = Song(id: 1, title: "Fixture", artist: "", pack: "", charts: [invalidChart])
        let forecast = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(targetScore: 9_800_000),
                                             songs: [song], scores: [:], futureCleared: true)
        XCTAssertEqual(forecast.resolution, .invalid(.invalidNotes))
        XCTAssertEqual(forecast.entry.threshold, .invalid(.invalidNotes))
        XCTAssertEqual(forecast.targetStatus, .unavailable(.invalidNotes))
        XCTAssertNil(forecast.candidate)
        XCTAssertEqual(forecast.deltaEstimatedPtt, 0)
    }

    func testUnreachableForecastDoesNotAlterBaselineOrPretendCandidateExists() {
        let forecast = PracticeGoals.forecast(chartID: 1, plan: ChartPlan(targetRating: 12.1),
                                             songs: [makeSong(ids: [1])], scores: [1: record(9_800_000)], futureCleared: nil)
        XCTAssertEqual(forecast.resolution, .unreachable)
        XCTAssertEqual(forecast.targetStatus, .pending)
        XCTAssertNil(forecast.candidate)
        XCTAssertEqual(forecast.deltaEstimatedPtt, 0)
    }

    private func makeChart(id: Int = 1, constant: Double = 10, notes: Int = 1417) -> Chart {
        Chart(id: id, songId: 1, difficulty: .ftr, level: "10", constant: constant,
              notes: notes, version: "", variant: nil)
    }

    private func makeSong(ids: [Int], constant: Double = 10) -> Song {
        Song(id: 1, title: "Fixture", artist: "", pack: "",
             charts: ids.map { makeChart(id: $0, constant: constant) })
    }

    private func record(_ score: Int, cleared: Bool? = nil) -> LocalScore {
        LocalScore(value: score, judgments: nil, cleared: cleared, updatedAt: 100)
    }
}
