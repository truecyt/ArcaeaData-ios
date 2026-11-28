import Foundation
import XCTest
@testable import ArcaeaCore

final class ChartPlanStoreTests: XCTestCase {
    func testIndependentUpdatesUseLatestPersistedValueAndSurviveReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("scores.db")
        let chart = Chart(id: 1, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil)
        do {
            let first = try ScoreStore(databaseURL: url)
            let second = try ScoreStore(databaseURL: url)
            try first.setFavorite(chartID: 1, favorite: true, updatedAt: 1)
            try second.setTarget(chart: chart, score: 9_800_000, updatedAt: 2)
            try first.setFavorite(chartID: 1, favorite: false, updatedAt: 3)
            XCTAssertEqual(try first.allPlans()[1], ChartPlan(targetScore: 9_800_000, updatedAt: 3))
            XCTAssertTrue(try first.history().isEmpty)
        }
        let reopened = try ScoreStore(databaseURL: url)
        XCTAssertEqual(try reopened.allPlans()[1]?.targetScore, 9_800_000)
        try reopened.setTarget(chart: chart, updatedAt: 4)
        XCTAssertTrue(try reopened.allPlans().isEmpty)
        try reopened.setTarget(chart: chart, grade: "EX+", updatedAt: 5)
        XCTAssertThrowsError(try reopened.setTarget(chart: chart, score: 10, grade: "EX", updatedAt: 6))
        XCTAssertThrowsError(try reopened.setTarget(chart: chart, score: 10_000_101, updatedAt: 6))
        XCTAssertThrowsError(try reopened.setTarget(chart: chart, grade: "PM", updatedAt: 6))
        XCTAssertThrowsError(try reopened.setTarget(chart: chart, rating: .nan, updatedAt: 6))
        XCTAssertThrowsError(try reopened.setTarget(chart: chart, rating: 11.3, updatedAt: 6))
        XCTAssertEqual(try reopened.allPlans()[1]?.targetGrade, "EX+")
        try reopened.setFavorite(chartID: 999999, favorite: true, updatedAt: 7)
        try reopened.removePlan(chartID: 999999)
        try reopened.removePlan(chartID: 999999)
        XCTAssertNil(try reopened.allPlans()[999999])
        XCTAssertTrue(try reopened.history().isEmpty)
    }
}
