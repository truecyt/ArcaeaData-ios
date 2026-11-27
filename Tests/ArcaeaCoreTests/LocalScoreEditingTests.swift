@testable import ArcaeaData
import ArcaeaCore
import Foundation
import XCTest

final class LocalScoreEditingTests: XCTestCase {
    func testDraftRejectsPartialAndConflictingJudgments() throws {
        var draft = ScoreDraft(record: nil, notes: 100)
        draft.score = "9700005"
        draft.far = "2"
        XCTAssertThrowsError(try draft.validatedScore()) {
            XCTAssertEqual($0 as? ScoreDraft.ValidationError, .incompleteJudgments)
        }

        draft.lost = "2"
        draft.shinyPure = "6"
        XCTAssertThrowsError(try draft.validatedScore()) {
            XCTAssertEqual($0 as? ScoreDraft.ValidationError, .shinyScoreMismatch)
        }

        draft.shinyPure = ""
        let validated = try draft.validatedScore()
        XCTAssertEqual(validated.judgments, Judgments(pure: 96, shinyPure: 5, far: 2, lost: 2))
        XCTAssertNil(validated.cleared)
    }

    func testDraftPrefillsExplicitJudgmentsAndCanBackfillTheBaseScore() throws {
        let record = LocalScore(
            value: 9_700_005,
            judgments: Judgments(pure: 96, shinyPure: 5, far: 2, lost: 2),
            cleared: false,
            updatedAt: 1
        )
        var draft = ScoreDraft(record: record, notes: 100)
        let saved = try draft.validatedScore()
        XCTAssertEqual(saved.judgments, record.judgments)
        XCTAssertEqual(saved.cleared, false)
        XCTAssertEqual(draft.shinyPure, "5")

        draft.shinyPure = ""
        try draft.backfillScore()
        XCTAssertEqual(draft.score, "9700000")
        XCTAssertEqual(try draft.validatedScore().judgments?.shinyPure, 0)

        draft.shinyPure = "97"
        XCTAssertThrowsError(try draft.backfillScore())
        XCTAssertEqual(draft.score, "9700000")
    }

    func testDraftRequiresAnExplicitCorrectionOfInconsistentStoredJudgments() throws {
        let record = LocalScore(
            value: 9_700_005,
            judgments: Judgments(pure: 95, shinyPure: 5, far: 2, lost: 2),
            cleared: true,
            updatedAt: 1
        )
        var draft = ScoreDraft(record: record, notes: 100)
        XCTAssertThrowsError(try draft.validatedScore()) {
            XCTAssertEqual($0 as? ScoreDraft.ValidationError, .storedJudgmentsNeedReview)
        }

        try draft.backfillScore()
        XCTAssertEqual(try draft.validatedScore().judgments?.pure, 96)
        XCTAssertEqual(try draft.validatedScore().cleared, true)
    }

    @MainActor
    func testSingleChartMutationUpdatesSharedBestAndPersistsItsSibling() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let scoresURL = base.appendingPathComponent("scores.db")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineCatalogProtocol.self]
        let store = AppStore(catalogRepository: CatalogRepository(baselineDatabaseURL: base.appendingPathComponent("catalog.db"),
                                                                   syncRoot: base),
                             scoresDatabaseURL: scoresURL, catalogSync: CatalogSync(syncRoot: base, sessionConfiguration: config))
        await store.load()
        await store.catalogCheckTask?.value

        let song = try XCTUnwrap(store.snapshot.songs.first { $0.charts.count >= 2 })
        let first = song.charts[0]
        let second = song.charts[1]
        let earliestUpdate = Int64(Date().timeIntervalSince1970 * 1000)
        try store.saveScore(chart: first, score: 9_000_000, judgments: nil, cleared: nil)
        try store.saveScore(chart: second, score: 9_800_000, judgments: nil, cleared: false)
        XCTAssertEqual(store.localBest.recordedCount, 2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(store.scores[first.id]?.updatedAt), earliestUpdate)

        try store.deleteScore(chartId: first.id)
        XCTAssertNil(store.scores[first.id])
        XCTAssertEqual(store.localBest.entries.map(\.id), [second.id])
        let persisted = try ScoreStore(databaseURL: scoresURL).allScores()
        XCTAssertEqual(persisted, store.scores)
        XCTAssertEqual(persisted[second.id]?.cleared, false)
    }
}

private final class OfflineCatalogProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
