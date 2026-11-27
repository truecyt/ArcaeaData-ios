@testable import ArcaeaData
import ArcaeaCore
import XCTest

final class ScoreDeletionSearchTests: XCTestCase {
    func testSearchIncludesScoredChartsOutsideBest50AndMatchesTheCorrectDifficulty() {
        let variant = ChartVariant(title: "Café Encore", artist: "Artist", pack: "Alternate Pack")
        let rankedCharts = (1...50).map { makeChart(id: $0, songId: $0) }
        let outsideBest = makeChart(id: 1001, songId: 1, difficulty: .byd, variant: variant)
        let unrecorded = makeChart(id: 1002, songId: 1, difficulty: .byd, variant: variant)
        let songs = rankedCharts.map { chart in
            Song(
                id: chart.songId,
                title: "Base Song",
                artist: "Artist",
                pack: "Base Pack",
                charts: chart.songId == 1 ? [chart, outsideBest, unrecorded] : [chart]
            )
        }
        let highScore = LocalScore(value: 10_000_000, judgments: nil, cleared: true, updatedAt: 1)
        let lowScore = LocalScore(value: 8_000_000, judgments: nil, cleared: false, updatedAt: 1)
        var scores = Dictionary(uniqueKeysWithValues: rankedCharts.map { ($0.id, highScore) })
        scores[outsideBest.id] = lowScore

        let best = LocalBest.from(songs: songs, scores: scores)
        XCTAssertEqual(best.recordedCount, 51)
        XCTAssertEqual(best.entries.count, 50)
        XCTAssertFalse(best.entries.contains { $0.id == outsideBest.id })
        XCTAssertEqual(ScoreDeletionSearch(songs: songs, scores: scores, query: "").matches.count, 51)
        for query in ["  CAFE  ENCORE  ", "alternate pack", "beyond 10", "ＢＹＤ", "１００１", "#1001"] {
            let result = ScoreDeletionSearch(songs: songs, scores: scores, query: query)
            XCTAssertEqual(result.matches.map(\.chart.id), [outsideBest.id], query)
            XCTAssertEqual(result.matches.first?.record, lowScore, query)
        }
        let base = ScoreDeletionSearch(songs: [songs[0]], scores: scores, query: "base pack")
        XCTAssertEqual(base.matches.map(\.chart.id), [1, outsideBest.id])
        XCTAssertTrue(ScoreDeletionSearch(songs: songs, scores: scores, query: "1002").matches.isEmpty)
        XCTAssertTrue(ScoreDeletionSearch(songs: songs, scores: scores, query: "100").matches.isEmpty)
    }

    func testUnknownScoreSearchAndConfirmationUseTheStoredID() throws {
        let record = LocalScore(value: 9_800_000, judgments: nil, cleared: nil, updatedAt: 1)
        let scores = [9999: record]
        let unfiltered = ScoreDeletionSearch(songs: [], scores: scores, query: "")
        let filtered = ScoreDeletionSearch(songs: [], scores: scores, query: "9999")
        XCTAssertTrue(unfiltered.matches.isEmpty)
        XCTAssertEqual(unfiltered.unavailableIDs, [9999])
        XCTAssertTrue(filtered.matches.isEmpty)
        XCTAssertEqual(filtered.unavailableIDs, [9999])
        XCTAssertEqual(ScoreDeletionSearch(songs: [], scores: scores, query: "#9999").unavailableIDs, [9999])
        XCTAssertTrue(ScoreDeletionSearch(songs: [], scores: scores, query: "BYD").unavailableIDs.isEmpty)

        let id = try XCTUnwrap(filtered.unavailableIDs.first)
        let prompt = ScoreDeletionPrompt(chartID: id, record: try XCTUnwrap(scores[id]))
        XCTAssertEqual(prompt.chartID, 9999)
        XCTAssertTrue(prompt.message.contains("谱面 #9999"))
        XCTAssertTrue(prompt.message.contains(formattedScore(record.value)))
    }

    private func makeChart(
        id: Int,
        songId: Int,
        difficulty: Difficulty = .ftr,
        variant: ChartVariant? = nil
    ) -> Chart {
        Chart(
            id: id, songId: songId, difficulty: difficulty, level: "10", constant: 10, notes: 1_000,
            version: "1", variant: variant
        )
    }
}
