import ArcaeaCore
@testable import ArcaeaData
import Foundation
import XCTest

final class PracticeGoalEditingTests: XCTestCase {
    func testScoreDraftParsesTrimmedIntegerAndRejectsInvalidNumbers() throws {
        var draft = PracticeGoalDraft(plan: ChartPlan(favorite: true), record: nil)
        draft.scoreText = " 9900000\n"
        let plan = try draft.validatedPlan(chart: chart)
        XCTAssertTrue(plan.favorite)
        XCTAssertEqual(plan.targetScore, 9_900_000)
        XCTAssertNil(plan.targetGrade)
        XCTAssertNil(plan.targetRating)
        for text in ["", "9.5", "9,5", "1e7", "-1", "999999999999999999999999"] {
            draft.scoreText = text
            XCTAssertThrowsError(try draft.validatedPlan(chart: chart))
        }
    }

    func testAllSevenGradeDraftsIncludeDZeroThreshold() throws {
        var draft = PracticeGoalDraft(plan: ChartPlan(), record: nil)
        draft.kind = .grade
        XCTAssertEqual(PracticeGoalDraft.grades, ["D", "C", "B", "A", "AA", "EX", "EX+"])
        for grade in PracticeGoalDraft.grades {
            draft.grade = grade
            let plan = try draft.validatedPlan(chart: chart)
            XCTAssertEqual(plan.targetGrade, grade)
            XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: chart, futureCleared: true),
                           .score(ChartPlan.gradeThresholds[grade]!))
        }
        draft.grade = "D"
        XCTAssertEqual(PracticeGoals.status(plan: try draft.validatedPlan(chart: chart), chart: chart, record: nil), .pending)
        draft.grade = "PM"
        XCTAssertThrowsError(try draft.validatedPlan(chart: chart))
    }

    func testRatingDraftRequiresFiniteNonnegativeNumber() throws {
        var draft = PracticeGoalDraft(plan: ChartPlan(targetRating: 10.2), record: nil)
        XCTAssertEqual(draft.kind, .rating)
        XCTAssertEqual(try draft.validatedPlan(chart: chart).targetRating, 10.2)
        for text in ["NaN", "nan", "inf", "Infinity", "-1", "", "1e999", "abc"] {
            draft.ratingText = text
            XCTAssertThrowsError(try draft.validatedPlan(chart: chart))
        }
        draft.ratingText = "0"
        XCTAssertEqual(try draft.validatedPlan(chart: chart).targetRating, 0)
    }

    func testRatingDraftAcceptsLocaleDecimalSeparatorAndCanonicalDotInput() throws {
        for identifier in ["fr_FR", "de_DE", "en_US"] {
            let locale = Locale(identifier: identifier)
            var draft = PracticeGoalDraft(plan: ChartPlan(favorite: true, targetRating: 10.2), record: nil)
            XCTAssertEqual(try draft.validatedPlan(chart: chart, locale: locale).targetRating, 10.2)
            let localized = identifier == "en_US" ? "10.2" : "10,2"
            for text in [localized, "10.2", " \(localized)\n"] {
                draft.ratingText = text
                let plan = try draft.validatedPlan(chart: chart, locale: locale)
                XCTAssertEqual(plan.targetRating, 10.2, "\(identifier) \(text)")
                XCTAssertTrue(plan.favorite)
                XCTAssertNil(plan.targetScore)
                XCTAssertNil(plan.targetGrade)
            }
            draft.ratingText = "0"
            XCTAssertEqual(try draft.validatedPlan(chart: chart, locale: locale).targetRating, 0)
        }
    }

    func testRatingDraftRejectsIncompleteNonfiniteAndNegativeLocalizedInput() {
        for identifier in ["fr_FR", "en_US"] {
            var draft = PracticeGoalDraft(plan: ChartPlan(targetRating: 10.2), record: nil)
            for text in ["", " ", ".", ",", "1e", "10.2abc", "10,2abc", "10,2.0", "10,2,0", "10.2.0", "10 2",
                         "NaN", "nan", "inf", "Infinity", "1e999", "-1", "-0,1", "-0.1"] {
                draft.ratingText = text
                XCTAssertThrowsError(try draft.validatedPlan(chart: chart, locale: Locale(identifier: identifier)),
                                     "\(identifier) \(text)")
            }
        }
        var draft = PracticeGoalDraft(plan: ChartPlan(targetRating: 10.2), record: nil)
        draft.ratingText = "10,2"
        XCTAssertThrowsError(try draft.validatedPlan(chart: chart, locale: Locale(identifier: "en_US")))
    }

    func testLocalizedRatingDraftPreservesTheoreticalLimitValidation() throws {
        var draft = PracticeGoalDraft(plan: ChartPlan(targetRating: 10.2), record: nil)
        let locale = Locale(identifier: "fr_FR")
        draft.ratingText = "12,2"
        XCTAssertEqual(try draft.validatedPlan(chart: chart, locale: locale).targetRating, 12.2)
        draft.ratingText = "12,200001"
        XCTAssertThrowsError(try draft.validatedPlan(chart: chart, locale: locale)) { error in
            guard let draftError = error as? PracticeDraftError,
                  case .goal(.exceedsTheoreticalMaximum) = draftError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
    }

    func testChangingTargetKindPersistsExactlyOneTarget() throws {
        var draft = PracticeGoalDraft(plan: ChartPlan(favorite: true, targetScore: 9_800_000), record: nil)
        draft.kind = .grade
        draft.grade = "EX+"
        let grade = try draft.validatedPlan(chart: chart)
        XCTAssertNil(grade.targetScore)
        XCTAssertNil(grade.targetRating)
        draft.kind = .rating
        draft.ratingText = "12.1"
        let rating = try draft.validatedPlan(chart: chart)
        XCTAssertNil(rating.targetScore)
        XCTAssertNil(rating.targetGrade)
        XCTAssertTrue(rating.favorite)
    }

    func testDraftValidationReusesCurrentChartTheoreticalLimit() throws {
        var draft = PracticeGoalDraft(plan: ChartPlan(targetScore: 10_001_000), record: nil)
        XCTAssertNoThrow(try draft.validatedPlan(chart: chart))
        let revisedChart = Chart(id: chart.id, songId: chart.songId, difficulty: .ftr, level: "10",
                                 constant: 10, notes: 20, version: "2", variant: nil)
        XCTAssertThrowsError(try draft.validatedPlan(chart: revisedChart))
        draft.scoreText = "10001001"
        XCTAssertThrowsError(try draft.validatedPlan(chart: chart))
        draft.kind = .rating
        draft.ratingText = "12.200001"
        XCTAssertThrowsError(try draft.validatedPlan(chart: chart))
        draft.ratingText = "12.1"
        draft.futureClear = .notCleared
        let plan = try draft.validatedPlan(chart: chart)
        XCTAssertEqual(PracticeGoals.resolveTarget(plan: plan, chart: chart, futureCleared: draft.futureClear.value), .unreachable)
        let actual = LocalScore(value: 10_000_000, judgments: nil, cleared: true, updatedAt: 1)
        XCTAssertEqual(PracticeGoals.status(plan: plan, chart: chart, record: actual), .achieved)
    }

    func testFutureClearDefaultsPreserveAllActualStatesAndNewRecordsUseTrue() {
        XCTAssertEqual(PracticeGoalDraft(plan: ChartPlan(), record: nil).futureClear, .cleared)
        let states: [(Bool?, PracticeFutureClear)] = [(true, .cleared), (false, .notCleared), (nil, .unknown)]
        for (clear, expected) in states {
            let record = LocalScore(value: 9_500_000, judgments: nil, cleared: clear, updatedAt: 1)
            var draft = PracticeGoalDraft(plan: ChartPlan(targetRating: 10.2), record: record)
            XCTAssertEqual(draft.futureClear, expected)
            XCTAssertEqual(draft.futureClear.value, clear)
            draft.futureClear = .cleared
            XCTAssertEqual(PracticeGoals.status(plan: ChartPlan(targetRating: 10.2), chart: chart, record: record),
                           clear == true ? .achieved : .pending)
        }
    }

    func testUnknownPlanRemainsSearchableWithTargetAndActualRecord() {
        let plan = ChartPlan(favorite: true, targetGrade: "EX")
        let record = LocalScore(value: 9_900_000, judgments: nil, cleared: nil, updatedAt: 1)
        let item = PracticeListItem(chartID: 999, plan: plan, songs: [], record: record)
        XCTAssertNil(item.chart)
        XCTAssertNil(item.song)
        XCTAssertEqual(item.record, record)
        XCTAssertEqual(item.title, "未收录谱面 #999")
        XCTAssertEqual(item.status, .unavailable(.missingChart))
        XCTAssertTrue(item.matches(query: "#999"))
        XCTAssertTrue(PracticeListFilter.favorites.includes(item))
        XCTAssertTrue(PracticeListFilter.pending.includes(item))
        XCTAssertFalse(PracticeListFilter.achieved.includes(item))
    }

    func testListFiltersRetainCompletedTargetsAndResolveCurrentCatalog() {
        let song = Song(id: 1, title: "Current title", artist: "Artist", pack: "Pack", charts: [chart])
        let record = LocalScore(value: 9_900_000, judgments: nil, cleared: false, updatedAt: 1)
        let item = PracticeListItem(chartID: chart.id, plan: ChartPlan(targetGrade: "EX"), songs: [song], record: record)
        XCTAssertEqual(item.title, "Current title")
        XCTAssertEqual(item.status, .achieved)
        XCTAssertTrue(item.matches(query: "artist"))
        XCTAssertTrue(item.matches(query: "#1"))
        XCTAssertTrue(PracticeListFilter.all.includes(item))
        XCTAssertTrue(PracticeListFilter.achieved.includes(item))
        XCTAssertFalse(PracticeListFilter.pending.includes(item))
        XCTAssertFalse(PracticeListFilter.favorites.includes(item))
    }

    func testRemovingTargetPreservesFavoriteAfterDatabaseReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("scores.db")
        do {
            let store = try ScoreStore(databaseURL: url)
            try store.setFavorite(chartID: chart.id, favorite: true, updatedAt: 1)
            try store.setTarget(chart: chart, grade: "EX", updatedAt: 2)
            try store.clearTarget(chartID: chart.id, updatedAt: 3)
        }
        let reopened = try ScoreStore(databaseURL: url)
        XCTAssertEqual(try reopened.allPlans()[chart.id], ChartPlan(favorite: true, updatedAt: 3))
        try reopened.setFavorite(chartID: 999, favorite: true, updatedAt: 4)
        try reopened.removePlan(chartID: 999)
        XCTAssertNil(try reopened.allPlans()[999])
    }

    private var chart: Chart {
        Chart(id: 1, songId: 1, difficulty: .ftr, level: "10", constant: 10, notes: 1_000, version: "1", variant: nil)
    }
}
